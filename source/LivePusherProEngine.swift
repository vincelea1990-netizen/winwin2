//
//  LivePusherProEngine.swift
//  LivePusherPro
//
//  采集与推流内核。
//  - 采集：我们自持 AVCaptureDevice 引用，自己控制对焦 / 曝光 / 变焦 / 补光 / 镜头切换
//  - 编码推流：HaishinKit（H.264 硬编 + RTMP 发送），关 B 帧、GOP 2s，保证快直播可播且不触发视频转码
//

import Foundation
import AVFoundation
import UIKit
import HaishinKit

/// 三档清晰度：超清 / 高清 / 流畅（放在类外，避免 @objcMembers 推断）
public enum LPPQuality: String {
    case superHD = "super"
    case high = "high"
    case smooth = "smooth"

    var spec: (width: Int, height: Int, fps: Int, bitrate: Int) {
        switch self {
        case .superHD: return (1080, 1920, 30, 5000)
        case .high:    return (1080, 1920, 24, 3000)
        case .smooth:  return (720, 1280, 24, 2000)
        }
    }

    var lower: LPPQuality? {
        switch self {
        case .superHD: return .high
        case .high:    return .smooth
        case .smooth:  return nil
        }
    }

    var higher: LPPQuality? {
        switch self {
        case .superHD: return nil
        case .high:    return .superHD
        case .smooth:  return .high
        }
    }

    var label: String {
        switch self {
        case .superHD: return "超清"
        case .high:    return "高清"
        case .smooth:  return "流畅"
        }
    }
}

@objc(LPPEngine)
@objcMembers
public class LPPEngine: NSObject {

    public static let shared = LPPEngine()

    /// 状态变化通知，LivePusherProModule 收到后通过 fireGlobalEvent 抛给 JS
    public static let stateNotification = Notification.Name("LPPEngineState")
    public static let statsNotification = Notification.Name("LPPEngineStats")

    // MARK: - 内部状态

    private var connection: RTMPConnection?
    private var stream: RTMPStream?
    private var previewView: LPPPreviewView?
    private var previewContainer: UIView?
    /// Page native host view carrying the preview layer (for periodic white-bg clearing)
    private var previewHost: UIView?
    /// Periodically clears nvue dynamically-rendered white backgrounds so they do not cover the camera layer
    private var clearBgTimer: Timer?

    /// 自建采集（原始帧送给美颜管线）
    private let capture = LPPCapture()
    /// 美颜 + 预览渲染（Swift-only 类型，标记 @nonobjc 避免 @objcMembers 推断报错）
    @nonobjc private let pipeline = LPPBeautyPipeline()
    private var currentDevice: AVCaptureDevice?
    private var currentPosition: AVCaptureDevice.Position = .back
    private var pushURL: String = ""
    private var publishedName: String = ""

    private var videoWidth: Int = 1080
    private var videoHeight: Int = 1920
    private var fps: Int = 30
    private var bitrateKbps: Int = 8000

    private var focusLocked = false
    private var exposureTimer: Timer?
    /// 推流用的图像格式描述（避免每帧重建）
    @nonobjc private var videoFormatDescription: CMVideoFormatDescription?

    // MARK: - 自检计数（白屏定位用）
    /// 采集回调到达帧数
    private var captureFrames = 0
    /// 美颜/像素处理后帧数
    private var processFrames = 0
    /// 成功送进编码器的帧数
    private var appendFrames = 0
    /// 像素处理失败次数
    private var processFail = 0
    /// CMSampleBuffer 组装失败次数
    private var sampleFail = 0
    /// 首帧尺寸 / 像素格式
    private var firstFrameInfo = ""
    /// 最近一次 CoreMedia 返回码
    private var lastCMStatus: Int32 = 0
    private var lastSBStatus: Int32 = 0

    // MARK: 清晰度档位

    /// 主播选的档位（目标）
    @nonobjc private var desiredQuality: LPPQuality = .high
    /// 当前实际在跑的档位（自动降档后会低于目标）
    @nonobjc private var activeQuality: LPPQuality = .high
    /// 是否允许网络差自动降档
    private var autoQuality = true
    private var lastQualityChange = Date.distantPast
    private var qualityTimer: Timer?

    public private(set) var isPreviewing = false
    public private(set) var isPushing = false

    private override init() {
        super.init()
    }

    // MARK: - 预览

    /// 启动预览。options: width / height / fps / camera
    public func startPreview(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let w = options["width"] as? Int { self.videoWidth = w }
            if let h = options["height"] as? Int { self.videoHeight = h }
            if let f = options["fps"] as? Int { self.fps = f }
            if let cam = options["camera"] as? String {
                self.currentPosition = (cam == "front") ? .front : .back
            }
            if let b = options["bitrate"] as? Int { self.bitrateKbps = b }

            do {
                // 相机权限：被拒的话 session 也能 startRunning，但一帧都不会来（表现就是预览白/黑 + 推流只有声音）
                let auth = AVCaptureDevice.authorizationStatus(for: .video)
                if auth == .denied || auth == .restricted {
                    completion(["code": -5, "msg": "相机权限被拒绝：请到 设置 → 商家直播 → 相机 里打开"])
                    self.postState("error", -5, "相机权限被拒绝")
                    return
                }
                if auth == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .video) { granted in
                        DispatchQueue.main.async {
                            if granted {
                                self.startPreview(options, completion: completion)
                            } else {
                                completion(["code": -5, "msg": "相机权限被拒绝：请到 设置 → 商家直播 → 相机 里打开"])
                                self.postState("error", -5, "相机权限被拒绝")
                            }
                        }
                    }
                    return
                }
                try self.configureAudioSession()
                try self.buildStreamIfNeeded()
                try self.attachCamera(position: self.currentPosition)
                self.stream?.attachAudio(AVCaptureDevice.default(for: .audio))
                applyVideoSettings()
                let onTop = (options["onTop"] as? NSNumber)?.boolValue ?? false
                self.installPreviewView(rect: LPPEngine.rectFromOptions(options), onTop: onTop)
                self.wireFrames()
                self.capture.start()
                self.isPreviewing = true
                self.configureContinuousAutofocus()
                self.startExposureGuard()
                // 2.5 秒后回采一次采集器状态，直接把「跑没跑/输出口在不在/格式多大」抛给 JS
                self.capture.snapshot { [weak self] info in
                    guard let self = self else { return }
                    NSLog("[LivePusherPro] 采集器状态 %@", info)
                    self.postState("camera", 0, info)
                }
                // 3 秒还没有一帧视频，直接报出来（这次不再静默失败）
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    guard let self = self, self.isPreviewing, self.captureFrames == 0 else { return }
                    self.capture.snapshot { info in
                        NSLog("[LivePusherPro] 3 秒无视频帧 %@", info)
                        self.postState("frames", -9, "3秒无视频帧 " + info)
                    }
                }
                completion(["code": 0, "msg": "preview ready"])
                self.postState("previewing", 0, "")
            } catch {
                completion(["code": -1, "msg": error.localizedDescription])
                self.postState("error", -1, error.localizedDescription)
            }
        }
    }

    // MARK: - 推流

    public func startPush(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let url = options["url"] as? String, !url.isEmpty else {
                completion(["code": -1, "msg": "推流地址为空"])
                return
            }
            guard let parsed = LPPEngine.parseRTMP(url) else {
                completion(["code": -1, "msg": "推流地址格式不对，需要 rtmp://"])
                return
            }
            do {
                try self.buildStreamIfNeeded()
                guard let connection = self.connection, let stream = self.stream else {
                    completion(["code": -1, "msg": "推流器未初始化"])
                    return
                }
                self.pushURL = url
                self.publishedName = parsed.streamName

                connection.connect(parsed.connectURL)
                stream.publish(parsed.streamName)
                self.isPushing = true
                if self.autoQuality { self.startQualityTimer() }
                completion(["code": 0, "msg": "pushing"])
                self.postState("connecting", 0, "")
            } catch {
                completion(["code": -1, "msg": error.localizedDescription])
                self.postState("error", -1, error.localizedDescription)
            }
        }
    }

    public func stopPush() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopQualityTimer()
            self.isPushing = false     // 先落标记，避免主动关播被当成弱网降档
            self.stream?.close()
            self.connection?.close()
            self.postState("disconnected", 0, "")
        }
    }

    public func stopAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopExposureGuard()
            self.stopQualityTimer()
            self.isPushing = false
            self.capture.onFrame = nil
            self.capture.stop()
            self.stream?.close()
            self.connection?.close()
            self.stream = nil
            self.connection = nil
            self.previewView?.removeFromSuperview()
            self.previewView = nil
            self.previewContainer?.removeFromSuperview()
            self.previewContainer = nil
            self.stopClearBgTimer()
            self.previewHost = nil
            self.isPushing = false
            self.isPreviewing = false
            self.focusLocked = false
            self.captureFrames = 0
            self.processFrames = 0
            self.appendFrames = 0
            self.processFail = 0
            self.sampleFail = 0
            self.firstFrameInfo = ""
            self.videoFormatDescription = nil
        }
    }

    // MARK: - 清晰度控制

    /// 切换清晰度档位。level: super / high / smooth；auto: 是否允许网络差时自动降档
    public func setQuality(_ cfg: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let raw = cfg["level"] as? String, let level = LPPQuality(rawValue: raw) {
                self.desiredQuality = level
                self.lastQualityChange = Date()
                self.applyQuality(level)
            }
            if let a = cfg["auto"] as? NSNumber {
                self.autoQuality = a.boolValue
            }
            if self.autoQuality {
                self.startQualityTimer()
            } else {
                self.qualityTimer?.invalidate()
                self.qualityTimer = nil
            }
            completion([
                "code": 0,
                "level": self.activeQuality.rawValue,
                "desired": self.desiredQuality.rawValue,
                "auto": self.autoQuality,
                "width": self.videoWidth,
                "height": self.videoHeight,
                "fps": self.fps,
                "bitrate": self.bitrateKbps
            ])
        }
    }

    /// 套用某个档位的分辨率 / 帧率 / 码率，并同步重选采集格式
    private func applyQuality(_ quality: LPPQuality) {
        let spec = quality.spec
        videoWidth = spec.width
        videoHeight = spec.height
        fps = spec.fps
        bitrateKbps = spec.bitrate
        activeQuality = quality
        applyVideoSettings()
        if let device = currentDevice {
            do {
                try device.lockForConfiguration()
                applyBestFormat(device)
                device.unlockForConfiguration()
            } catch { }
        }
    }

    /// 上行拥塞 → 降一档（15 秒冷却，避免抖动）
    private func handleCongestion() {
        guard autoQuality else { return }
        let now = Date()
        guard now.timeIntervalSince(lastQualityChange) > 15 else { return }
        guard let lower = activeQuality.lower else { return }
        lastQualityChange = now
        applyQuality(lower)
        NSLog("[LivePusherPro] 上行拥塞，自动降到 %@ %dkbps", lower.label, bitrateKbps)
        postState("quality", 0, "\(lower.rawValue)|\(bitrateKbps)")
    }

    /// 稳定 60 秒后往回升一档，最多回到主播选的档位
    private func maybeUpgrade() {
        guard autoQuality else { return }
        guard activeQuality != desiredQuality else { return }
        guard Date().timeIntervalSince(lastQualityChange) > 60 else { return }
        guard let higher = activeQuality.higher else { return }
        // 不超过主播选的目标档
        let allowed: LPPQuality
        if desiredQuality == .smooth { allowed = .smooth }
        else if desiredQuality == .high { allowed = (higher == .superHD) ? .high : higher }
        else { allowed = higher }
        guard allowed != activeQuality else { return }
        lastQualityChange = Date()
        applyQuality(allowed)
        NSLog("[LivePusherPro] 网络恢复，升到 %@ %dkbps", allowed.label, bitrateKbps)
        postState("quality", 0, "\(allowed.rawValue)|\(bitrateKbps)")
    }

    private func startQualityTimer() {
        qualityTimer?.invalidate()
        qualityTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.maybeUpgrade()
        }
    }

    private func stopQualityTimer() {
        qualityTimer?.invalidate()
        qualityTimer = nil
    }

    // MARK: - 相机控制

    public func switchCamera(_ completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let target: AVCaptureDevice.Position = (self.currentPosition == .back) ? .front : .back
            do {
                try self.attachCamera(position: target)
                self.currentPosition = target
                self.focusLocked = false
                if target == .front { self.setTorchInternal(false) }
                self.configureContinuousAutofocus()
                completion(["code": 0, "msg": target == .front ? "front" : "back"])
            } catch {
                completion(["code": -1, "msg": error.localizedDescription])
            }
        }
    }

    public func setZoom(_ factor: CGFloat, completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1, "msg": "设备未就绪"]); return
        }
        let range = zoomRange(for: device)
        let clamped = min(max(factor, range.min), range.max)
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
            completion(["code": 0, "zoom": Double(clamped)])
        } catch {
            completion(["code": -1, "msg": "变焦失败：\(error.localizedDescription)"])
        }
    }

    public func getZoomRange(_ completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1]); return
        }
        let r = zoomRange(for: device)
        completion([
            "code": 0,
            "min": Double(r.min),
            "max": Double(r.max),
            "optical": Double(r.optical),
            "factor": Double(device.videoZoomFactor)
        ])
    }

    /// 点击对焦，x / y 为 0~1 归一化坐标
    public func tapFocus(x: CGFloat, y: CGFloat, completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1, "msg": "设备未就绪"]); return
        }
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = device.focusPointOfInterest
                device.exposureMode = .autoExpose
            }
            device.unlockForConfiguration()
            focusLocked = true
            // 1.5 秒后转回连续对焦，避免珠宝移动后一直虚
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.configureContinuousAutofocus()
            }
            completion(["code": 0])
        } catch {
            completion(["code": -1, "msg": error.localizedDescription])
        }
    }

    public func resetContinuousFocus() {
        focusLocked = false
        configureContinuousAutofocus()
    }

    public func setExposureBias(_ bias: Float, completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1]); return
        }
        do {
            try device.lockForConfiguration()
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            let maxBias = device.maxExposureTargetBias
            device.setExposureTargetBias(min(max(bias, -maxBias), maxBias), completionHandler: nil)
            device.unlockForConfiguration()
            completion(["code": 0, "bias": Double(bias)])
        } catch {
            completion(["code": -1, "msg": error.localizedDescription])
        }
    }

    public func setTorch(_ on: Bool, completion: @escaping ([String: Any]) -> Void) {
        setTorchInternal(on)
        completion(["code": 0])
    }

    public func setMuted(_ muted: Bool) {
        if muted {
            stream?.attachAudio(nil)
        } else {
            stream?.attachAudio(AVCaptureDevice.default(for: .audio))
        }
    }

    public func setVideoConfig(_ cfg: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        if let w = cfg["width"] as? Int { videoWidth = w }
        if let h = cfg["height"] as? Int { videoHeight = h }
        if let f = cfg["fps"] as? Int { fps = f }
        if let b = cfg["bitrate"] as? Int { bitrateKbps = b }
        applyVideoSettings()
        // 分辨率/帧率变了，采集格式要跟着重选，否则又是"编 1080P、采 4K"的浪费
        if let device = currentDevice {
            do {
                try device.lockForConfiguration()
                applyBestFormat(device)
                device.unlockForConfiguration()
            } catch { }
        }
        completion(["code": 0, "width": videoWidth, "height": videoHeight, "fps": fps, "bitrate": bitrateKbps])
    }

    public func status() -> [String: Any] {
        var d: [String: Any] = [
            "previewing": isPreviewing,
            "pushing": isPushing,
            "width": videoWidth,
            "height": videoHeight,
            "fps": fps,
            "bitrate": bitrateKbps,
            "camera": currentPosition == .front ? "front" : "back"
        ]
        if let device = currentDevice { d["zoom"] = Double(device.videoZoomFactor) }
        d["beauty"] = pipeline.params.dictionary()
        d["quality"] = [
            "level": activeQuality.rawValue,
            "desired": desiredQuality.rawValue,
            "auto": autoQuality,
            "bitrate": bitrateKbps
        ]
        d["diag"] = [
            "capture": captureFrames,
            "process": processFrames,
            "push": appendFrames,
            "processFail": processFail,
            "sampleFail": sampleFail,
            "cm": Int(lastCMStatus),
            "sb": Int(lastSBStatus),
            "first": firstFrameInfo
        ]
        return d
    }

    // MARK: - 内部实现

    private func buildStreamIfNeeded() throws {
        if stream != nil { return }
        let conn = RTMPConnection()
        let s = RTMPStream(connection: conn)
        s.delegate = self
        connection = conn
        stream = s
    }

    private func applyVideoSettings() {
        guard let stream = stream else { return }

        // HaishinKit 1.9.x：设置项是结构体，码率单位是 bit/s
        var video = VideoCodecSettings()
        video.videoSize = CGSize(width: CGFloat(videoWidth), height: CGFloat(videoHeight))
        video.bitRate = bitrateKbps * 1000
        video.profileLevel = "H264MainAutoLevel"
        video.maxKeyFrameIntervalDuration = 2   // GOP 2s，快直播建议值
        video.allowFrameReordering = false      // 关 B 帧，避免腾讯云去 B 帧转码费
        video.isHardwareEncoderEnabled = true
        stream.videoSettings = video

        var audio = AudioCodecSettings()
        audio.bitRate = 128 * 1000
        stream.audioSettings = audio
    }

    private func attachCamera(position: AVCaptureDevice.Position) throws {
        guard let device = LPPEngine.pickDevice(position: position) else {
            throw NSError(domain: "LPP", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "找不到可用摄像头"])
        }
        currentDevice = device
        try device.lockForConfiguration()
        applyBestFormat(device)
        device.unlockForConfiguration()
        // 绑定到自建采集器（不用 HaishinKit 的 attachCamera，否则插不进美颜）
        try capture.attach(device: device)
    }

    /// 选采集格式：跟随目标输出尺寸，短边不超过目标（竖屏 1080x1920 就取短边 1080），
    /// 并保证帧率够用。绝不主动爬到 4K —— 4K 逐帧美颜会烫手、掉帧。
    private func applyBestFormat(_ device: AVCaptureDevice) {
        let targetShort = min(videoWidth, videoHeight)
        var best: AVCaptureDevice.Format?
        var bestScore = Int.max
        var fallback: AVCaptureDevice.Format?
        var fallbackScore = 0

        for f in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let short = min(Int(dims.width), Int(dims.height))
            let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0

            if short <= targetShort {
                // 兜底：不超过目标的格式里取最大的
                let score = short * 1000 + Int(maxFPS)
                if score > fallbackScore {
                    fallbackScore = score
                    fallback = f
                }
            }
            guard short == targetShort, short >= 720 else { continue }
            guard maxFPS >= Double(fps) - 1 else { continue }
            // 短边完全匹配时，帧率越贴近目标越好（不取 60/120 这种浪费算力的）
            let score = Int(abs(maxFPS - Double(fps)) * 10)
            if score < bestScore {
                bestScore = score
                best = f
            }
        }

        guard let chosen = best ?? fallback else { return }
        device.activeFormat = chosen
        let maxFPS = chosen.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30
        let want = min(Double(fps), maxFPS)
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(want))
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(want))
    }

    private func configureContinuousAutofocus() {
        guard let device = currentDevice else { return }
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            NSLog("[LivePusherPro] 连续对焦设置失败: %@", error.localizedDescription)
        }
    }

    /// 只在明显过曝时轻微压暗，避免每 3 秒抢一次设备锁
    private func startExposureGuard() {
        stopExposureGuard()
        exposureTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            guard let self = self, let device = self.currentDevice else { return }
            guard device.exposureMode == .continuousAutoExposure else { return }
            do {
                try device.lockForConfiguration()
                if device.exposureTargetOffset > 1.0 {
                    let target = max(device.exposureTargetOffset * -0.3, -0.6)
                    device.setExposureTargetBias(Float(target), completionHandler: nil)
                }
                device.unlockForConfiguration()
            } catch { }
        }
    }

    private func stopExposureGuard() {
        exposureTimer?.invalidate()
        exposureTimer = nil
    }

    private func setTorchInternal(_ on: Bool) {
        guard let device = currentDevice, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        } catch { }
    }

    /// 预览层铺在页面原生视图的最底层：相机先画，nvue 的按钮/文字再盖在上面；
    /// rect 由 JS 用 boundingClientRect 量出来传进来，保证画面正好落在 nvue 那块占位区域。
    /// onTop=true 时直接挂到 window 最上层（纯排查用，UI 会被盖住）。
    private func installPreviewView(rect: (frame: CGRect?, radius: CGFloat), onTop: Bool) {
        if previewView != nil { return }
        let container = UIView(frame: UIScreen.main.bounds)
        container.backgroundColor = .black
        container.isUserInteractionEnabled = false

        let requestedFrame = rect.frame
        let view = LPPPreviewView(frame: requestedFrame ?? container.bounds, device: nil)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if rect.radius > 0 {
            view.layer.cornerRadius = rect.radius
            view.layer.masksToBounds = true
        }
        container.addSubview(view)

        let window = UIApplication.shared.keyWindow
            ?? UIApplication.shared.windows.first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.windows.first

        if let win = window {
            if onTop {
                container.frame = win.bounds
                win.addSubview(container)
                NSLog("[LivePusherPro] 预览层挂到 window 顶层")
            } else if let host = LPPEngine.findPageHostView(win) {
                container.frame = host.bounds
                // JS boundingClientRect 坐标相对当前页面窗口；预览容器却挂在原生 host 上。
                // 直接把页面坐标赋给 host 子视图，在 host 有安全区/导航栏偏移时会错位，
                // 表现为预览有采集帧但用户看到白底。先从 window 坐标转换到 host 坐标。
                if let pageFrame = requestedFrame {
                    let frameInHost = host.convert(pageFrame, from: win)
                    view.frame = frameInHost
                    NSLog("[LivePusherPro] 预览坐标 window=%@ host=%@ converted=%@",
                          NSStringFromCGRect(pageFrame), NSStringFromCGRect(host.bounds),
                          NSStringFromCGRect(frameInHost))
                }
                host.insertSubview(container, at: 0)
                // 页面容器若是白色不透明底，会把下面的相机整块盖住 → 沿途全部清成透明
                var node: UIView? = host
                var depth = 0
                while let v = node, depth < 8 {
                    v.backgroundColor = .clear
                    v.isOpaque = false
                    node = v.superview
                    depth += 1
                }
                // nvue 页面的白色底其实在挂载点的“子视图”里（Weex 根视图），清祖先没用，
                // 这里把挂载点下面所有“白色不透明”的视图递归清成透明，画面才露得出来。
                var cleared: [String] = []
                LPPEngine.clearWhiteBackgrounds(host, skip: container, depth: 0, out: &cleared)
                self.previewHost = host
                self.startClearBgTimer()
                NSLog("[LivePusherPro] 预览层挂到 %@ frame=%@ 清白底 %d 个 %@",
                      NSStringFromClass(type(of: host)), NSStringFromCGRect(view.frame), cleared.count, cleared.prefix(5).joined(separator: ","))
                self.postState("preview", 0,
                               "host=" + NSStringFromClass(type(of: host)) + " cleared=" + String(cleared.count)
                               + " " + cleared.prefix(4).joined(separator: ","))
                NSLog("[LivePusherPro] 预览层挂到 %@", NSStringFromClass(type(of: host)))
            } else if let root = win.rootViewController?.view {
                container.frame = root.bounds
                root.insertSubview(container, at: 0)
                NSLog("[LivePusherPro] 预览层退化为 rootViewController 底层")
            } else {
                win.addSubview(container)
            }
        }

        previewView = view
        previewContainer = container
    }

    /// 找到承载当前页面的原生视图：优先 uni-app 的 UniNView / 页面根视图，退回最上层 VC 的 view。
    /// 相机层必须垫在页面背景之上、nvue 内容之下，否则要么白屏、要么按钮被挡。
    /// nvue renders white background views asynchronously and dynamically, covering the camera layer below.
    /// Periodically clear white backgrounds under the host view and keep the preview container at the bottom.
    /// High frequency for the first 3s (covers nvue render window), then lower frequency; released in stopAll.
    private func startClearBgTimer() {
        stopClearBgTimer()
        clearBgTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.tickClearBg()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self else { return }
            self.stopClearBgTimer()
            self.clearBgTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.tickClearBg()
            }
        }
    }

    private func tickClearBg() {
        guard let host = previewHost, let container = previewContainer else { return }
        host.insertSubview(container, at: 0)
        var cleared: [String] = []
        LPPEngine.clearWhiteBackgrounds(host, skip: container, depth: 0, out: &cleared)
    }

    private func stopClearBgTimer() {
        clearBgTimer?.invalidate()
        clearBgTimer = nil
    }

    @nonobjc static func findPageHostView(_ window: UIWindow) -> UIView? {
        var candidates: [UIView] = []
        func walk(_ v: UIView, _ depth: Int) {
            if depth > 8 { return }
            let cls = NSStringFromClass(type(of: v))
            let big = v.bounds.width >= window.bounds.width - 1 && v.bounds.height >= window.bounds.height - 1
            if big && (cls.contains("Uni") || cls.contains("NVue") || cls.contains("NVUE") || cls.contains("Page")) {
                candidates.append(v)
            }
            for sub in v.subviews { walk(sub, depth + 1) }
        }
        if let root = window.rootViewController?.view { walk(root, 0) }
        // 取层级最深（最贴近页面内容）的那个
        return candidates.last ?? LPPEngine.deepestVisibleView(window.rootViewController)
    }

    /// 把页面里"白色不透明"的背景递归清成透明（跳过相机层自己）。
    /// 只清接近纯白的底色，彩色按钮/卡片不受影响。
    @nonobjc static func clearWhiteBackgrounds(_ view: UIView, skip: UIView?, depth: Int, out: inout [String]) {
        if depth > 12 { return }
        if let skip = skip, view === skip { return }
        if let bg = view.backgroundColor, bg.cgColor.alpha > 0.01 {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if bg.getRed(&r, green: &g, blue: &b, alpha: &a), r > 0.90, g > 0.90, b > 0.90, a > 0.5 {
                view.backgroundColor = .clear
                view.isOpaque = false
                out.append(NSStringFromClass(type(of: view)))
            }
        }
        for sub in view.subviews {
            clearWhiteBackgrounds(sub, skip: skip, depth: depth + 1, out: &out)
        }
    }

    @nonobjc static func deepestVisibleView(_ vc: UIViewController?) -> UIView? {
        guard let vc = vc else { return nil }
        if let presented = vc.presentedViewController, !presented.isBeingDismissed {
            return deepestVisibleView(presented) ?? presented.view
        }
        var child: UIViewController? = vc.children.last
        if let nav = vc as? UINavigationController, let top = nav.topViewController {
            child = top
        }
        if let tab = vc as? UITabBarController, let sel = tab.selectedViewController {
            child = sel
        }
        if let child = child, child.viewIfLoaded != nil {
            return deepestVisibleView(child) ?? child.view
        }
        return vc.viewIfLoaded
    }

    /// 采集回调：美颜 → 预览渲染 → 推流
    private func wireFrames() {
        capture.onFrame = { [weak self] pixelBuffer, pts in
            guard let self = self else { return }
            self.captureFrames += 1
            if self.captureFrames == 1 {
                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
                self.firstFrameInfo = "\(w)x\(h) fmt=\(fmt)"
                NSLog("[LivePusherPro] 首帧到达 %@", self.firstFrameInfo)
                self.postState("firstframe", 0, self.firstFrameInfo)
            }
            guard let result = self.pipeline.process(pixelBuffer) else {
                self.processFail += 1
                return
            }
            self.processFrames += 1
            self.previewView?.push(result.image)

            if self.captureFrames % 30 == 0 {
                let info = "cap=\(self.captureFrames) proc=\(self.processFrames) push=\(self.appendFrames) pFail=\(self.processFail) sFail=\(self.sampleFail) cm=\(self.lastCMStatus) sb=\(self.lastSBStatus) px=\(self.pipeline.lastPixel) \(self.firstFrameInfo)"
                NSLog("[LivePusherPro] 帧自检 %@", info)
                self.postState("frames", 0, info)
            }

            guard self.isPushing, let stream = self.stream else { return }
            // 1.9.x 的 append 只收 CMSampleBuffer，这里把美颜后的 CVPixelBuffer 包一层
            if let sample = self.makeSampleBuffer(result.buffer, pts: pts) {
                stream.append(sample)
                self.appendFrames += 1
            } else {
                self.sampleFail += 1
            }
        }
    }

    /// CVPixelBuffer → CMSampleBuffer（附带时间戳，编码器按此计算帧间隔）
    @nonobjc private func makeSampleBuffer(_ pixelBuffer: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        var format = videoFormatDescription
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: pixelBuffer) {
            var created: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            )
            self.lastCMStatus = status
            guard status == noErr else {
                NSLog("[LivePusherPro] 格式描述创建失败 status=%d", status)
                return nil
            }
            format = created
            videoFormatDescription = created
        }
        guard let fmt = format else { return nil }

        let interval = Double(fps) > 0 ? 1.0 / Double(fps) : 1.0 / 30.0
        var timing = CMSampleTimingInfo(
            duration: CMTime(seconds: interval, preferredTimescale: 600),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: fmt,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        self.lastSBStatus = status
        guard status == noErr else {
            NSLog("[LivePusherPro] CMSampleBuffer 组装失败 status=%d", status)
            return nil
        }
        return sample
    }

    /// 美颜参数（0~1）。珠宝档建议 smooth 0.2~0.35、sharpen 0.4~0.6
    public func setBeauty(_ cfg: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        if let v = cfg["enabled"] as? NSNumber { pipeline.params.enabled = v.boolValue }
        if let v = cfg["smooth"] as? NSNumber { pipeline.params.smooth = min(max(v.floatValue, 0), 1) }
        if let v = cfg["whiten"] as? NSNumber { pipeline.params.whiten = min(max(v.floatValue, 0), 1) }
        if let v = cfg["rosy"] as? NSNumber { pipeline.params.rosy = min(max(v.floatValue, 0), 1) }
        if let v = cfg["sharpen"] as? NSNumber { pipeline.params.sharpen = min(max(v.floatValue, 0), 1) }
        var data = pipeline.params.dictionary()
        data["code"] = 0
        completion(data)
    }

    // MARK: - 工具

    /// 解析 JS 传来的预览区域（px，等同 iOS 的 point）
    @nonobjc static func rectFromOptions(_ options: [String: Any]) -> (frame: CGRect?, radius: CGFloat) {
        guard let r = options["rect"] as? [String: Any] else { return (nil, 0) }
        let x = (r["x"] as? NSNumber)?.doubleValue ?? 0
        let y = (r["y"] as? NSNumber)?.doubleValue ?? 0
        let w = (r["w"] as? NSNumber)?.doubleValue ?? 0
        let h = (r["h"] as? NSNumber)?.doubleValue ?? 0
        let radius = (r["radius"] as? NSNumber)?.doubleValue ?? 0
        guard w > 1, h > 1 else { return (nil, 0) }
        return (CGRect(x: x, y: y, width: w, height: h), CGFloat(radius))
    }

    static func pickDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .builtInDualWideCamera,
            .builtInTripleCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: position
        )
        // 优先虚拟多摄（支持 0.5x 超广角），否则退回广角
        return discovery.devices.first { $0.deviceType == .builtInTripleCamera }
            ?? discovery.devices.first { $0.deviceType == .builtInDualWideCamera }
            ?? discovery.devices.first { $0.deviceType == .builtInWideAngleCamera }
    }

    private func zoomRange(for device: AVCaptureDevice) -> (min: CGFloat, max: CGFloat, optical: CGFloat) {
        let minZ = max(device.minAvailableVideoZoomFactor, 1.0)
        let optical = device.virtualDeviceSwitchOverVideoZoomFactors
            .compactMap { $0 as? NSNumber }
            .first?.doubleValue ?? 1.0
        let cap = max(device.activeFormat.videoZoomFactorUpscaleThreshold, 1.0)
        return (minZ, min(cap, 3.0), CGFloat(optical))
    }

    /// rtmp://host/app/stream?txSecret=..&txTime=.. → connect: rtmp://host/app, streamName: stream?txSecret=..&txTime=..
    static func parseRTMP(_ url: String) -> (connectURL: String, streamName: String)? {
        guard url.lowercased().hasPrefix("rtmp") else { return nil }
        guard let qIndex = url.firstIndex(of: "?") else {
            let parts = url.components(separatedBy: "/")
            guard parts.count >= 5 else { return nil }
            let name = parts.last ?? ""
            let connect = parts.dropLast().joined(separator: "/")
            return (connect, name)
        }
        let base = String(url[url.startIndex..<qIndex])
        let query = String(url[url.index(after: qIndex)...])
        var parts = base.components(separatedBy: "/")
        guard parts.count >= 5 else { return nil }
        let name = parts.removeLast()
        let connect = parts.joined(separator: "/")
        return (connect, "\(name)?\(query)")
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
    }

    private func postState(_ value: String, _ code: Int, _ msg: String) {
        NotificationCenter.default.post(name: LPPEngine.stateNotification,
                                        object: nil,
                                        userInfo: ["value": value, "code": code, "msg": msg])
    }
}

// MARK: - IOStreamDelegate（HaishinKit 1.9.x）

extension LPPEngine: IOStreamDelegate {

    @nonobjc public func stream(_ stream: IOStream, track: UInt8, didInput buffer: AVAudioBuffer, when: AVAudioTime) {
        // 音频由 HaishinKit 自己编码，这里不用接管
    }

    @nonobjc public func stream(_ stream: IOStream, track: UInt8, didInput buffer: CMSampleBuffer) {
        // 视频帧我们自己 append，不用回调
    }

    @nonobjc public func stream(_ stream: IOStream, videoErrorOccurred error: IOVideoUnitError) {
        postState("error", -2, "视频编码错误：\(error)")
    }

    @nonobjc public func stream(_ stream: IOStream, audioErrorOccurred error: IOAudioUnitError) {
        postState("error", -3, "音频错误：\(error)")
    }

    @nonobjc public func stream(_ stream: IOStream, willChangeReadyState state: IOStream.ReadyState) {
    }

    @nonobjc public func stream(_ stream: IOStream, didChangeReadyState state: IOStream.ReadyState) {
        switch state {
        case .publishing:
            postState("publishing", 0, "")
        case .closed:
            // 弱网最常见的结果就是 RTMP 被断掉：这里降一档再重连，避免一直用高码率硬顶
            if isPushing {
                postState("disconnected", 0, "")
                handleCongestion()
            }
        case .publish:
            postState("connecting", 0, "")
        default:
            break
        }
    }

    @nonobjc public func stream(_ stream: IOStream, sessionWasInterrupted session: AVCaptureSession,
                       reason: AVCaptureSession.InterruptionReason?) {
        postState("interrupted", -4, "采集被打断")
    }

    @nonobjc public func stream(_ stream: IOStream, sessionInterruptionEnded session: AVCaptureSession) {
        postState("interruptionEnded", 0, "")
    }
}
