// SPDX-License-Identifier: AGPL-3.0-only
// Protocol flow adapted from MOTO-HUB ThinkerRideTransport.kt (16b14b8).
// Copyright (C) 2026 Vincenzo Buonomano and the MOTO-HUB contributors.
import Foundation

final class ThinkerRideConnection: @unchecked Sendable {
    private let condition = NSCondition()
    private var closed = false
    private var error: Error?
    private var resources: [TailingSocket] = []
    private var video: TailingSocket?
    private var paired = false
    private var timers: [DispatchSourceTimer] = []
    private let ble = ThinkerRideBLE()
    private let profile: MotorcycleProfile
    private let width: Int
    private let height: Int
    private let siqi: Bool
    private var deliveredKeyframe = false
    private let log: (String) -> Void
    init(profile: MotorcycleProfile, width: Int? = nil, height: Int? = nil, log: @escaping (String) -> Void) {
        self.profile = profile
        self.width = width ?? profile.width
        self.height = height ?? profile.height
        self.siqi = profile == .kove525X
        self.log = log
    }
    private func track(_ sock: TailingSocket) throws -> TailingSocket {
        condition.lock(); defer { condition.unlock() }
        guard !closed else { sock.close(); throw TailingError.closed }
        resources.append(sock); return sock
    }
    func start(local: String, target: String, device: UUID?) throws -> (Int, Int) {
        do {
            if !siqi && device == nil { throw ConfigurationError(CWL("请先扫描并选择仪表蓝牙。")) }
            // All listeners must be ready before BLE mirror-start makes the dash dial in.
            // 525X listens on every interface, matching MoTou, so the dash can dial the phone.
            let bindAddress = siqi ? "0.0.0.0" : local
            for port: UInt16 in [17818, 15457, 15456] {
                let listener = try track(TailingSocket.listening(localIP: bindAddress, port: port))
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    if siqi {
                        serveSiqi(listener, port: port, target: target)
                        return
                    }
                    do {
                        let socket = try track(listener.accept(remoteIP: target))
                        listener.close()
                        switch port {
                        case 17818: try control(socket)
                        case 15457: pulse(socket, interval: 0.2)
                        default:
                            try socket.write(ThinkerRideProtocol.videoHeader(width: width, height: height))
                            pulse(socket, interval: 2)
                            condition.lock(); video = socket; condition.broadcast(); condition.unlock()
                        }
                    } catch { fail(error) }
                }
            }
            ble.connect(id: device, byteCat: profile.byteCatBLE, resilient: siqi, ready: { [weak self] in
                guard let self else { return }
                self.condition.lock(); self.paired = true; self.condition.broadcast(); self.condition.unlock()
                self.log(self.siqi ? "525X 蓝牙已唤醒仪表" : "ThinkerRide 蓝牙已确认配对并请求投屏")
            }, failure: { [weak self] message in
                guard let self else { return }
                if self.siqi { self.log(message) } else { self.fail(ConfigurationError(message)) }
            })
            condition.lock(); defer { condition.unlock() }
            let deadline = Date().addingTimeInterval(90)
            while !closed && error == nil && (video == nil || (!siqi && !paired)) {
                if !condition.wait(until: deadline) {
                    throw TailingError.timeout(siqi ? "等待仪表回连视频" : "等待仪表回连视频；450 Rally 请在仪表上长按向上键")
                }
            }
            try checkLocked(); return (width, height)
        } catch { close(); throw error }
    }
    /// 摩投思骑服务端：端口保持监听，控制口立即发送开场报文，视频口只写画面头和 H.264。
    private func serveSiqi(_ listener: TailingSocket, port: UInt16, target: String) {
        var previous: TailingSocket?
        while true {
            condition.lock()
            let stop = closed
            condition.unlock()
            if stop { return }
            do {
                let socket = try listener.accept(remoteIP: target, allowAnyPeer: siqi)
                previous?.close()
                previous = try track(socket)
                switch port {
                case 17818:
                    log("525X 仪表控制通道已连接")
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        do { try siqiControl(socket) } catch { }
                    }
                case 15457:
                    replacePulse(socket, interval: 0.45)
                    drain(socket)
                default:
                    try socket.write(ThinkerRideProtocol.videoHeader(width: width, height: height))
                    condition.lock()
                    video = socket
                    deliveredKeyframe = false
                    condition.broadcast()
                    condition.unlock()
                    log("525X 仪表视频通道已连接，已发送 \(width)×\(height) 画面头")
                    drain(socket)
                }
            } catch {
                condition.lock()
                let stop = closed
                condition.unlock()
                if stop { return }
                fail(error)
                return
            }
        }
    }
    private func siqiControl(_ socket: TailingSocket) throws {
        try socket.write(ThinkerRideProtocol.siqiOpening)
        log("525X 已发送摩投 17818 开场")
        let naviStart = ThinkerRideProtocol.siqiNaviStart
        let naviInfo = ThinkerRideProtocol.siqiNaviInfo
        var pending = Data()
        var ticks = 0
        while true {
            let slice = Date().addingTimeInterval(2)
            while Date() < slice {
                do {
                    pending.append(try socket.readExactly(1, timeout: 0.2))
                    if pending.count > 4096 { pending.removeFirst(pending.count - 2048) }
                    if let text = String(data: pending, encoding: .utf8),
                       text.contains("NAVI") || text.contains("get_") || text.contains("status") {
                        try socket.write(naviStart + naviInfo)
                        pending.removeAll()
                    }
                } catch let error as TailingError {
                    if case .timeout = error { continue }
                    throw error
                }
            }
            ticks += 1
            var chunk = ThinkerRideProtocol.keepalive + naviInfo
            if ticks % 2 == 0 { chunk += naviStart }
            try socket.write(chunk)
        }
    }
    private func drain(_ socket: TailingSocket) {
        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                do { _ = try socket.readExactly(256, timeout: 1) }
                catch let error as TailingError {
                    if case .timeout = error { continue }
                    return
                } catch { return }
            }
        }
    }
    private func replacePulse(_ socket: TailingSocket, interval: Double) {
        condition.lock()
        let previous = timers
        timers.removeAll()
        condition.unlock()
        previous.forEach { $0.cancel() }
        pulse(socket, interval: interval, fatal: false)
    }
    private func control(_ socket: TailingSocket) throws {
        try socket.write(ThinkerRideProtocol.controlJSON(["msg_id": 27, "func": "TUC", "act": "GET"]))
        var first = true
        while true {
            let head = [UInt8](try socket.readExactly(2, timeout: 15))
            let lengthBytes = [UInt8](try socket.readExactly(4))
            let count = lengthBytes.reduce(0) { ($0 << 8) | Int($1) }
            guard count <= 65536 else { throw TailingError.protocolFailure("ThinkerRide 控制长度异常") }
            if head == [0xee, 0xfd] {
                let payload = try socket.readExactly(count)
                guard try socket.readExactly(1)[0] == 255 else { throw TailingError.protocolFailure("ThinkerRide 控制尾标记异常") }
                if let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
                   object["func"] as? String == "TUC", let active = object["tucs"] as? NSNumber, active.intValue != 1 {
                    throw TailingError.protocolFailure("仪表互联尚未激活，请先通过官方应用完成激活")
                }
            } else if head == [2, 1], count == 0 {
                try socket.write(ThinkerRideProtocol.keepalive)
            } else if head.first == 1 {
                _ = try socket.readExactly(count)
            } else { throw TailingError.protocolFailure("ThinkerRide 未知控制帧") }
            if first {
                first = false; Thread.sleep(forTimeInterval: 0.1)
                try socket.write(ThinkerRideProtocol.handshake)
                for query in [2, 1] { try socket.write(ThinkerRideProtocol.controlJSON(["msg_id": 27, "func": "INSIDENAVI", "query": query])) }
            }
        }
    }
    private func pulse(_ socket: TailingSocket, interval: Double, fatal: Bool = true) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            do { try socket.write(ThinkerRideProtocol.keepalive, timeout: 2) }
            catch { if fatal { self?.fail(error) } }
        }
        condition.lock()
        if closed { condition.unlock(); timer.cancel(); timer.resume(); return }
        timers.append(timer); timer.resume(); condition.unlock()
    }
    func checkHealth() throws { condition.lock(); defer { condition.unlock() }; try checkLocked() }
    func send(_ frame: Data, keyframe: Bool = false) throws {
        condition.lock()
        let socket = video
        var pass = true
        if siqi && !deliveredKeyframe {
            if keyframe { deliveredKeyframe = true } else { pass = false }
        }
        do { try checkLocked(); condition.unlock() } catch { condition.unlock(); throw error }
        guard pass, let socket else { if pass { throw TailingError.closed }; return }
        try socket.write(frame)
    }
    private func checkLocked() throws { if closed { throw TailingError.closed }; if let error { throw error } }
    private func fail(_ error: Error) {
        condition.lock(); if !closed { self.error = error }; condition.broadcast(); condition.unlock()
    }
    func close() {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        closed = true; let sockets = resources; resources.removeAll(); video = nil
        let activeTimers = timers; timers.removeAll(); condition.broadcast(); condition.unlock()
        activeTimers.forEach { $0.cancel() }; sockets.forEach { $0.close() }; ble.stop()
    }
}
