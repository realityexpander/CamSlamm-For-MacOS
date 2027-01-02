import CoreMedia
import Foundation
import Network
import os

// MARK: - RTMP Endpoint Parsing

public struct RTMPEndpoint: Equatable, Sendable {
    public let scheme: String
    public let host: String
    public let port: UInt16
    public let useTLS: Bool
    public let app: String
    public let tcUrl: String

    public static func parse(_ rawURL: String) throws -> RTMPEndpoint {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let schemeRaw = components.scheme?.lowercased(),
              (schemeRaw == "rtmp" || schemeRaw == "rtmps"),
              let host = components.host,
              !host.isEmpty else {
            throw LiveStreamError.invalidServerURL(rawURL)
        }

        let useTLS = schemeRaw == "rtmps"
        let port = UInt16(components.port ?? (useTLS ? 443 : 1935))
        var path = components.path
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty else {
            throw LiveStreamError.invalidServerURL(rawURL)
        }

        let portSuffix: String
        if let explicitPort = components.port {
            portSuffix = ":\(explicitPort)"
        } else {
            portSuffix = ""
        }
        let tcUrl = "\(schemeRaw)://\(host)\(portSuffix)/\(path)"
        return RTMPEndpoint(
            scheme: schemeRaw,
            host: host,
            port: port,
            useTLS: useTLS,
            app: path,
            tcUrl: tcUrl
        )
    }
}

// MARK: - AMF0 Codec

public enum AMF0Value: Equatable, Sendable {
    case number(Double)
    case boolean(Bool)
    case string(String)
    case object([(String, AMF0Value)])
    case null

    public static func == (lhs: AMF0Value, rhs: AMF0Value) -> Bool {
        switch (lhs, rhs) {
        case (.number(let a), .number(let b)): return a == b
        case (.boolean(let a), .boolean(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.null, .null): return true
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default:
            return false
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    public var objectValue: [String: AMF0Value]? {
        if case .object(let pairs) = self {
            var dict: [String: AMF0Value] = [:]
            for (k, v) in pairs { dict[k] = v }
            return dict
        }
        return nil
    }
}

public enum AMF0Codec {
    public static func encode(_ values: [AMF0Value]) -> Data {
        var out = Data()
        for value in values {
            append(value, to: &out)
        }
        return out
    }

    public static func encodeECMAArray(_ entries: [(String, AMF0Value)]) -> Data {
        var out = Data()
        out.append(0x08) // ECMA array marker
        var countBE = UInt32(entries.count).bigEndian
        out.append(contentsOf: withUnsafeBytes(of: &countBE) { Array($0) })
        for (key, value) in entries {
            appendShortString(key, to: &out)
            append(value, to: &out)
        }
        out.append(contentsOf: [0x00, 0x00, 0x09]) // Object end marker
        return out
    }

    private static func append(_ value: AMF0Value, to out: inout Data) {
        switch value {
        case .number(let num):
            out.append(0x00)
            var bits = num.bitPattern.bigEndian
            out.append(contentsOf: withUnsafeBytes(of: &bits) { Array($0) })
        case .boolean(let flag):
            out.append(0x01)
            out.append(flag ? 0x01 : 0x00)
        case .string(let str):
            let utf8 = Array(str.utf8)
            if utf8.count <= Int(UInt16.max) {
                out.append(0x02)
                var lenBE = UInt16(utf8.count).bigEndian
                out.append(contentsOf: withUnsafeBytes(of: &lenBE) { Array($0) })
                out.append(contentsOf: utf8)
            } else {
                out.append(0x0C) // Long string
                var lenBE = UInt32(utf8.count).bigEndian
                out.append(contentsOf: withUnsafeBytes(of: &lenBE) { Array($0) })
                out.append(contentsOf: utf8)
            }
        case .object(let pairs):
            out.append(0x03)
            for (key, val) in pairs {
                appendShortString(key, to: &out)
                append(val, to: &out)
            }
            out.append(contentsOf: [0x00, 0x00, 0x09])
        case .null:
            out.append(0x05)
        }
    }

    private static func appendShortString(_ str: String, to out: inout Data) {
        let utf8 = Array(str.utf8.prefix(Int(UInt16.max)))
        var lenBE = UInt16(utf8.count).bigEndian
        out.append(contentsOf: withUnsafeBytes(of: &lenBE) { Array($0) })
        out.append(contentsOf: utf8)
    }

    public static func decodeAll(_ data: Data) -> [AMF0Value] {
        var results: [AMF0Value] = []
        var offset = 0
        let bytes = Array(data)
        while offset < bytes.count {
            guard let val = decodeNext(bytes, offset: &offset) else { break }
            results.append(val)
        }
        return results
    }

    private static func decodeNext(_ bytes: [UInt8], offset: inout Int) -> AMF0Value? {
        guard offset < bytes.count else { return nil }
        let marker = bytes[offset]
        offset += 1
        switch marker {
        case 0x00: // Number
            guard offset + 8 <= bytes.count else { return nil }
            var raw: UInt64 = 0
            for i in 0..<8 {
                raw = (raw << 8) | UInt64(bytes[offset + i])
            }
            offset += 8
            return .number(Double(bitPattern: raw))
        case 0x01: // Boolean
            guard offset < bytes.count else { return nil }
            let val = bytes[offset] != 0
            offset += 1
            return .boolean(val)
        case 0x02: // String
            guard let str = decodeShortString(bytes, offset: &offset) else { return nil }
            return .string(str)
        case 0x03: // Object
            var pairs: [(String, AMF0Value)] = []
            while offset + 2 <= bytes.count {
                let len = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
                if len == 0 && offset + 2 < bytes.count && bytes[offset + 2] == 0x09 {
                    offset += 3
                    break
                }
                guard let key = decodeShortString(bytes, offset: &offset),
                      let val = decodeNext(bytes, offset: &offset) else {
                    break
                }
                pairs.append((key, val))
            }
            return .object(pairs)
        case 0x05, 0x06: // Null / Undefined
            return .null
        case 0x08: // ECMA Array
            guard offset + 4 <= bytes.count else { return nil }
            offset += 4
            var pairs: [(String, AMF0Value)] = []
            while offset + 2 <= bytes.count {
                let len = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
                if len == 0 && offset + 2 < bytes.count && bytes[offset + 2] == 0x09 {
                    offset += 3
                    break
                }
                guard let key = decodeShortString(bytes, offset: &offset),
                      let val = decodeNext(bytes, offset: &offset) else {
                    break
                }
                pairs.append((key, val))
            }
            return .object(pairs)
        default:
            return nil
        }
    }

    private static func decodeShortString(_ bytes: [UInt8], offset: inout Int) -> String? {
        guard offset + 2 <= bytes.count else { return nil }
        let len = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
        offset += 2
        guard offset + len <= bytes.count else { return nil }
        let slice = bytes[offset..<(offset + len)]
        offset += len
        return String(bytes: slice, encoding: .utf8)
    }
}

// MARK: - FLV Media Tag Framing

public enum FLVMuxer {
    /// Builds an AVCDecoderConfigurationRecord wrapped in an FLV AVC sequence header tag payload.
    public static func makeAVCSequenceHeader(sps: Data, pps: Data) -> Data {
        guard sps.count >= 4, !pps.isEmpty else { return Data() }
        var out = Data()
        out.append(contentsOf: [0x17, 0x00, 0x00, 0x00, 0x00]) // Keyframe + AVC + SequenceHeader + CTS=0
        out.append(0x01)       // configurationVersion
        out.append(sps[1])     // AVCProfileIndication
        out.append(sps[2])     // profile_compatibility
        out.append(sps[3])     // AVCLevelIndication
        out.append(0xFF)       // lengthSizeMinusOne = 3 (4-byte NALU lengths)
        out.append(0xE1)       // numOfSequenceParameterSets = 1
        var spsLen = UInt16(sps.count).bigEndian
        out.append(contentsOf: withUnsafeBytes(of: &spsLen) { Array($0) })
        out.append(sps)
        out.append(0x01)       // numOfPictureParameterSets = 1
        var ppsLen = UInt16(pps.count).bigEndian
        out.append(contentsOf: withUnsafeBytes(of: &ppsLen) { Array($0) })
        out.append(pps)
        return out
    }

    /// Wraps AVCC length-prefixed H.264 NALU data in an FLV AVC NALU tag payload.
    public static func makeAVCVideoPayload(
        avccData: Data,
        isKeyframe: Bool,
        compositionTimeOffsetMs: Int32 = 0
    ) -> Data {
        var out = Data(capacity: 5 + avccData.count)
        out.append(isKeyframe ? 0x17 : 0x27) // FrameType (1=key, 2=inter) + CodecID (7=AVC)
        out.append(0x01)                     // AVCPacketType = 1 (NALU)
        let cts = UInt32(bitPattern: compositionTimeOffsetMs)
        out.append(UInt8((cts >> 16) & 0xFF))
        out.append(UInt8((cts >> 8) & 0xFF))
        out.append(UInt8(cts & 0xFF))
        out.append(avccData)
        return out
    }

    /// Builds an AAC-LC 48 kHz Stereo AudioSpecificConfig wrapped in an FLV AAC sequence header tag payload.
    /// AudioSpecificConfig: objectType=2 (AAC-LC, 5 bits), samplingFreqIndex=3 (48kHz, 4 bits), channelConfig=2 (stereo, 4 bits)
    /// -> 00010 0011 0010 000 = 0x11 0x90.
    public static func makeAACSequenceHeader(sampleRate: Int = 48_000, channels: Int = 2) -> Data {
        let freqIndex: UInt8
        switch sampleRate {
        case 96_000: freqIndex = 0
        case 88_200: freqIndex = 1
        case 64_000: freqIndex = 2
        case 48_000: freqIndex = 3
        case 44_100: freqIndex = 4
        case 32_000: freqIndex = 5
        default: freqIndex = 3
        }
        let ch = UInt8(max(1, min(2, channels)))
        let objectType: UInt8 = 2 // AAC-LC
        let byte0 = (objectType << 3) | (freqIndex >> 1)
        let byte1 = ((freqIndex & 0x01) << 7) | (ch << 3)
        return Data([0xAF, 0x00, byte0, byte1])
    }

    /// Wraps a raw AAC frame payload in an FLV AAC raw tag payload.
    public static func makeAACAudioPayload(rawAACFrame: Data) -> Data {
        var out = Data(capacity: 2 + rawAACFrame.count)
        out.append(0xAF) // SoundFormat=10 (AAC), 44kHz marker, 16-bit, Stereo
        out.append(0x01) // AACPacketType = 1 (Raw)
        out.append(rawAACFrame)
        return out
    }

    /// Builds the RTMP `@setDataFrame` / `onMetaData` script payload.
    public static func makeOnMetaDataPayload(
        width: Int,
        height: Int,
        videoBitrateKbps: Int,
        fps: Int,
        audioBitrateKbps: Int
    ) -> Data {
        var out = AMF0Codec.encode([.string("@setDataFrame"), .string("onMetaData")])
        out.append(AMF0Codec.encodeECMAArray([
            ("width", .number(Double(width))),
            ("height", .number(Double(height))),
            ("videodatarate", .number(Double(videoBitrateKbps))),
            ("framerate", .number(Double(fps))),
            ("videocodecid", .number(7)),
            ("audiodatarate", .number(Double(audioBitrateKbps))),
            ("audiosamplerate", .number(48_000)),
            ("audiosamplesize", .number(16)),
            ("stereo", .boolean(true)),
            ("audiocodecid", .number(10)),
            ("encoder", .string("CamSlamm macOS"))
        ]))
        return out
    }
}

// MARK: - RTMP Chunk Framing

public enum RTMPChunkFramer {
    /// Splits an RTMP message into Type-0 header + Type-3 continuation chunks for a negotiated `chunkSize`.
    public static func frameMessage(
        chunkStreamID: UInt8,
        timestampMs: UInt32,
        messageTypeID: UInt8,
        messageStreamID: UInt32,
        payload: Data,
        chunkSize: Int = 4096
    ) -> Data {
        let safeChunkSize = max(128, chunkSize)
        var out = Data(capacity: payload.count + 32)

        let useExtendedTS = timestampMs >= 0x00FF_FFFF
        let headerTS: UInt32 = useExtendedTS ? 0x00FF_FFFF : timestampMs

        // Type 0 basic header (csid 2..63)
        out.append(chunkStreamID & 0x3F)
        // Timestamp (3 bytes big-endian)
        out.append(UInt8((headerTS >> 16) & 0xFF))
        out.append(UInt8((headerTS >> 8) & 0xFF))
        out.append(UInt8(headerTS & 0xFF))
        // Message length (3 bytes big-endian)
        let len = UInt32(payload.count)
        out.append(UInt8((len >> 16) & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        // Message Type ID (1 byte)
        out.append(messageTypeID)
        // Message Stream ID (4 bytes LITTLE-endian per RTMP spec)
        var streamIDLittle = messageStreamID.littleEndian
        out.append(contentsOf: withUnsafeBytes(of: &streamIDLittle) { Array($0) })
        // Extended Timestamp if needed
        if useExtendedTS {
            var extBE = timestampMs.bigEndian
            out.append(contentsOf: withUnsafeBytes(of: &extBE) { Array($0) })
        }

        let bytes = Array(payload)
        var offset = 0
        var isFirst = true
        while offset < bytes.count || isFirst {
            if !isFirst {
                // Type 3 continuation header
                out.append(0xC0 | (chunkStreamID & 0x3F))
                if useExtendedTS {
                    var extBE = timestampMs.bigEndian
                    out.append(contentsOf: withUnsafeBytes(of: &extBE) { Array($0) })
                }
            }
            let take = min(safeChunkSize, bytes.count - offset)
            if take > 0 {
                out.append(contentsOf: bytes[offset..<(offset + take)])
                offset += take
            }
            isFirst = false
        }

        return out
    }
}

// MARK: - Native Network.framework RTMP / RTMPS Publisher

/// Lightweight native RTMP / RTMPS publisher using Apple's `Network.framework` (`NWConnection`)
/// with TLS support, RTMP C0/C1/C2 handshake, AMF0 command negotiation, send-buffer telemetry, and RTT estimation.
public final class RTMPPublisher: Sendable {
    public enum Event: Sendable {
        case connectedAndPublishing
        case failed(String)
        case disconnected(String)
    }

    private struct PublisherState: @unchecked Sendable {
        var connection: NWConnection?
        var endpoint: RTMPEndpoint?
        var streamKey: String = ""
        var isHandshakeComplete: Bool = false
        var isPublishing: Bool = false
        var receiveBuffer = Data()
        var peerChunkSize: Int = 128
        let localChunkSize: Int = 4096
        var messageStreamID: UInt32 = 1
        var nextTransactionID: Double = 1
        var pendingConnectTxnID: Double = 0
        var pendingCreateStreamTxnID: Double = 0
        var chunkHeaders: [UInt8: ChunkHeaderState] = [:]
        var chunkBuffers: [UInt8: Data] = [:]
        var pendingSendBytes: Int = 0
        var estimatedRTTMs: Double = 40
        var connectSentTime: TimeInterval = 0
        var onEvent: (@Sendable (Event) -> Void)?
    }

    private struct ChunkHeaderState {
        var timestamp: UInt32 = 0
        var messageLength: Int = 0
        var messageTypeID: UInt8 = 0
        var messageStreamID: UInt32 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: PublisherState())
    private let queue = DispatchQueue(label: "com.camslamm.streaming.rtmp", qos: .userInitiated)

    public init() {}

    public var isPublishing: Bool {
        state.withLock { $0.isPublishing }
    }

    public var pendingSendBytes: Int {
        state.withLock { $0.pendingSendBytes }
    }

    public var estimatedRTTMs: Double {
        state.withLock { $0.estimatedRTTMs }
    }

    public func setOnEvent(_ handler: (@Sendable (Event) -> Void)?) {
        state.withLock { $0.onEvent = handler }
    }

    public func connect(endpoint: RTMPEndpoint, streamKey: String) {
        disconnect()

        let params: NWParameters
        if endpoint.useTLS {
            let tlsOptions = NWProtocolTLS.Options()
            params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        } else {
            params = NWParameters.tcp
        }

        let nwHost = NWEndpoint.Host(endpoint.host)
        let nwPort = NWEndpoint.Port(rawValue: endpoint.port) ?? .https
        let conn = NWConnection(host: nwHost, port: nwPort, using: params)

        state.withLockUnchecked { st in
            st.connection = conn
            st.endpoint = endpoint
            st.streamKey = streamKey
            st.isHandshakeComplete = false
            st.isPublishing = false
            st.receiveBuffer.removeAll(keepingCapacity: true)
            st.peerChunkSize = 128
            st.messageStreamID = 1
            st.nextTransactionID = 1
            st.pendingConnectTxnID = 0
            st.pendingCreateStreamTxnID = 0
            st.chunkHeaders.removeAll()
            st.chunkBuffers.removeAll()
            st.pendingSendBytes = 0
        }

        conn.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.beginHandshake()
            case .failed(let err):
                self.handleFailure("Network error: \(err.localizedDescription)")
            case .waiting(let err):
                self.handleFailure("Waiting for network: \(err.localizedDescription)")
            case .cancelled:
                break
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    public func disconnect() {
        let conn: NWConnection? = state.withLockUnchecked { st in
            let existing = st.connection
            st.connection = nil
            st.isHandshakeComplete = false
            st.isPublishing = false
            st.pendingSendBytes = 0
            return existing
        }
        conn?.stateUpdateHandler = nil
        conn?.cancel()
    }

    public func sendMetadata(_ payload: Data) {
        sendRTMPMessage(chunkStreamID: 4, timestampMs: 0, messageTypeID: 18, payload: payload)
    }

    public func sendVideo(payload: Data, timestampMs: UInt32) {
        sendRTMPMessage(chunkStreamID: 6, timestampMs: timestampMs, messageTypeID: 9, payload: payload)
    }

    public func sendAudio(payload: Data, timestampMs: UInt32) {
        sendRTMPMessage(chunkStreamID: 4, timestampMs: timestampMs, messageTypeID: 8, payload: payload)
    }

    // MARK: - Handshake & Command Negotiation

    private func beginHandshake() {
        var c0c1 = Data(capacity: 1537)
        c0c1.append(0x03) // RTMP version 3
        c0c1.append(contentsOf: [UInt8](repeating: 0, count: 8)) // time + zero
        var randomBytes = [UInt8](repeating: 0, count: 1528)
        for i in 0..<randomBytes.count {
            randomBytes[i] = UInt8.random(in: 0...255)
        }
        c0c1.append(contentsOf: randomBytes)

        state.withLock { $0.connectSentTime = Date().timeIntervalSinceReferenceDate }
        sendRaw(c0c1)
        receiveLoop()
    }

    private func receiveLoop() {
        let conn: NWConnection? = state.withLockUnchecked { $0.connection }
        guard let conn else { return }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.handleFailure("Socket read error: \(error.localizedDescription)")
                return
            }
            if let content, !content.isEmpty {
                self.processIncomingData(content)
            }
            if isComplete {
                self.handleDisconnect("Server closed the RTMP connection.")
                return
            }
            self.receiveLoop()
        }
    }

    private func processIncomingData(_ data: Data) {
        let shouldSendConnect: Bool = state.withLock { st -> Bool in
            st.receiveBuffer.append(data)
            if !st.isHandshakeComplete {
                guard st.receiveBuffer.count >= 3073 else { return false }
                let version = st.receiveBuffer[0]
                guard version == 0x03 else {
                    return false
                }
                let s1 = st.receiveBuffer.subdata(in: 1..<1537)
                st.receiveBuffer.removeSubrange(0..<3073)
                st.isHandshakeComplete = true
                let rtt = max(5, (Date().timeIntervalSinceReferenceDate - st.connectSentTime) * 1000.0)
                st.estimatedRTTMs = rtt
                // Echo S1 as C2
                let conn = st.connection
                let c2 = s1
                conn?.send(content: c2, completion: .idempotent)
                return true
            }
            return false
        }

        if shouldSendConnect {
            sendSetChunkSize(4096)
            sendConnectCommand()
        }

        parseIncomingChunks()
    }

    private func sendSetChunkSize(_ size: Int) {
        var payload = Data(capacity: 4)
        var sizeBE = UInt32(size).bigEndian
        payload.append(contentsOf: withUnsafeBytes(of: &sizeBE) { Array($0) })
        sendRTMPMessage(chunkStreamID: 2, timestampMs: 0, messageTypeID: 1, streamIDOverride: 0, payload: payload)
    }

    private func sendConnectCommand() {
        let (endpoint, txnID): (RTMPEndpoint?, Double) = state.withLock { st in
            let id = st.nextTransactionID
            st.nextTransactionID += 1
            st.pendingConnectTxnID = id
            st.connectSentTime = Date().timeIntervalSinceReferenceDate
            return (st.endpoint, id)
        }
        guard let endpoint else { return }

        let payload = AMF0Codec.encode([
            .string("connect"),
            .number(txnID),
            .object([
                ("app", .string(endpoint.app)),
                ("type", .string("nonprivate")),
                ("flashVer", .string("FMLE/3.0 (compatible; CamSlamm/0.2)")),
                ("tcUrl", .string(endpoint.tcUrl)),
                ("fpad", .boolean(false)),
                ("capabilities", .number(15)),
                ("audioCodecs", .number(0x0400)), // SUPPORT_SND_AAC
                ("videoCodecs", .number(0x0080)), // SUPPORT_VID_H264
                ("videoFunction", .number(1))
            ])
        ])
        sendRTMPMessage(chunkStreamID: 3, timestampMs: 0, messageTypeID: 20, streamIDOverride: 0, payload: payload)
    }

    private func sendCreateStreamAndPublishPrep() {
        let (streamKey, releaseTxn, fcTxn, createTxn): (String, Double, Double, Double) = state.withLock { st in
            let r = st.nextTransactionID; st.nextTransactionID += 1
            let f = st.nextTransactionID; st.nextTransactionID += 1
            let c = st.nextTransactionID; st.nextTransactionID += 1
            st.pendingCreateStreamTxnID = c
            return (st.streamKey, r, f, c)
        }

        let releasePayload = AMF0Codec.encode([.string("releaseStream"), .number(releaseTxn), .null, .string(streamKey)])
        sendRTMPMessage(chunkStreamID: 3, timestampMs: 0, messageTypeID: 20, streamIDOverride: 0, payload: releasePayload)

        let fcPayload = AMF0Codec.encode([.string("FCPublish"), .number(fcTxn), .null, .string(streamKey)])
        sendRTMPMessage(chunkStreamID: 3, timestampMs: 0, messageTypeID: 20, streamIDOverride: 0, payload: fcPayload)

        let createPayload = AMF0Codec.encode([.string("createStream"), .number(createTxn), .null])
        sendRTMPMessage(chunkStreamID: 3, timestampMs: 0, messageTypeID: 20, streamIDOverride: 0, payload: createPayload)
    }

    private func sendPublishCommand(streamID: UInt32) {
        let (streamKey, txnID): (String, Double) = state.withLock { st in
            st.messageStreamID = streamID
            let id = st.nextTransactionID
            st.nextTransactionID += 1
            return (st.streamKey, id)
        }
        let payload = AMF0Codec.encode([
            .string("publish"),
            .number(txnID),
            .null,
            .string(streamKey),
            .string("live")
        ])
        sendRTMPMessage(chunkStreamID: 4, timestampMs: 0, messageTypeID: 20, streamIDOverride: streamID, payload: payload)
    }

    private func parseIncomingChunks() {
        while true {
            let (shouldContinue, completedMessage): (Bool, (typeID: UInt8, payload: Data)?) = state.withLock { st in
                guard st.isHandshakeComplete, !st.receiveBuffer.isEmpty else { return (false, nil) }
                let bytes = Array(st.receiveBuffer)
                var pos = 0

                let basic = bytes[pos]
                pos += 1
                let fmt = (basic >> 6) & 0x03
                var csid = basic & 0x3F
                if csid == 0 {
                    guard pos < bytes.count else { return (false, nil) }
                    csid = bytes[pos] &+ 64
                    pos += 1
                } else if csid == 1 {
                    guard pos + 1 < bytes.count else { return (false, nil) }
                    pos += 2
                }

                var header = st.chunkHeaders[csid] ?? ChunkHeaderState()
                switch fmt {
                case 0:
                    guard pos + 11 <= bytes.count else { return (false, nil) }
                    header.timestamp = (UInt32(bytes[pos]) << 16) | (UInt32(bytes[pos + 1]) << 8) | UInt32(bytes[pos + 2])
                    header.messageLength = (Int(bytes[pos + 3]) << 16) | (Int(bytes[pos + 4]) << 8) | Int(bytes[pos + 5])
                    header.messageTypeID = bytes[pos + 6]
                    header.messageStreamID = UInt32(bytes[pos + 7])
                        | (UInt32(bytes[pos + 8]) << 8)
                        | (UInt32(bytes[pos + 9]) << 16)
                        | (UInt32(bytes[pos + 10]) << 24)
                    pos += 11
                case 1:
                    guard pos + 7 <= bytes.count else { return (false, nil) }
                    header.timestamp = (UInt32(bytes[pos]) << 16) | (UInt32(bytes[pos + 1]) << 8) | UInt32(bytes[pos + 2])
                    header.messageLength = (Int(bytes[pos + 3]) << 16) | (Int(bytes[pos + 4]) << 8) | Int(bytes[pos + 5])
                    header.messageTypeID = bytes[pos + 6]
                    pos += 7
                case 2:
                    guard pos + 3 <= bytes.count else { return (false, nil) }
                    header.timestamp = (UInt32(bytes[pos]) << 16) | (UInt32(bytes[pos + 1]) << 8) | UInt32(bytes[pos + 2])
                    pos += 3
                default:
                    break
                }

                if header.timestamp == 0x00FF_FFFF {
                    guard pos + 4 <= bytes.count else { return (false, nil) }
                    pos += 4
                }

                let existingBuf = st.chunkBuffers[csid] ?? Data()
                let remaining = max(0, header.messageLength - existingBuf.count)
                let chunkLen = min(remaining, st.peerChunkSize)
                guard pos + chunkLen <= bytes.count else { return (false, nil) }

                var updatedBuf = existingBuf
                if chunkLen > 0 {
                    updatedBuf.append(contentsOf: bytes[pos..<(pos + chunkLen)])
                    pos += chunkLen
                }

                st.receiveBuffer.removeSubrange(0..<pos)
                st.chunkHeaders[csid] = header

                if updatedBuf.count >= header.messageLength {
                    st.chunkBuffers[csid] = Data()
                    return (true, (header.messageTypeID, updatedBuf))
                } else {
                    st.chunkBuffers[csid] = updatedBuf
                    return (true, nil)
                }
            }

            if let msg = completedMessage {
                handleRTMPMessage(typeID: msg.typeID, payload: msg.payload)
            }
            if !shouldContinue { break }
        }
    }

    private func handleRTMPMessage(typeID: UInt8, payload: Data) {
        switch typeID {
        case 1: // Set Chunk Size
            guard payload.count >= 4 else { return }
            let size = (Int(payload[0]) << 24) | (Int(payload[1]) << 16) | (Int(payload[2]) << 8) | Int(payload[3])
            state.withLock { $0.peerChunkSize = max(128, min(65_536, size & 0x7FFF_FFFF)) }
        case 4: // User Control Message (PingRequest = 6 -> PingResponse = 7)
            guard payload.count >= 6 else { return }
            let eventType = (UInt16(payload[0]) << 8) | UInt16(payload[1])
            if eventType == 6 {
                var pong = Data([0x00, 0x07])
                pong.append(payload.subdata(in: 2..<6))
                sendRTMPMessage(chunkStreamID: 2, timestampMs: 0, messageTypeID: 4, streamIDOverride: 0, payload: pong)
            }
        case 20: // AMF0 Command
            let values = AMF0Codec.decodeAll(payload)
            guard let command = values.first?.stringValue else { return }
            let txnID = values.count > 1 ? (values[1].numberValue ?? 0) : 0

            if command == "_result" {
                let (connectTxn, createTxn) = state.withLock { st -> (Double, Double) in
                    if txnID == st.pendingConnectTxnID {
                        let rtt = max(5, (Date().timeIntervalSinceReferenceDate - st.connectSentTime) * 1000.0)
                        st.estimatedRTTMs = rtt
                    }
                    return (st.pendingConnectTxnID, st.pendingCreateStreamTxnID)
                }
                if txnID == connectTxn {
                    sendCreateStreamAndPublishPrep()
                } else if txnID == createTxn {
                    let streamIDNum = values.count > 3 ? (values[3].numberValue ?? 1) : 1
                    sendPublishCommand(streamID: UInt32(max(1, Int(streamIDNum))))
                }
            } else if command == "onStatus" {
                if values.count > 3, let info = values[3].objectValue,
                   let code = info["code"]?.stringValue {
                    if code == "NetStream.Publish.Start" {
                        let cb = state.withLock { st -> (@Sendable (Event) -> Void)? in
                            st.isPublishing = true
                            return st.onEvent
                        }
                        cb?(.connectedAndPublishing)
                    } else if code.contains("Failed") || code.contains("Rejected") || code.contains("BadName") {
                        let desc = info["description"]?.stringValue ?? code
                        handleFailure("Publish rejected: \(desc)")
                    }
                }
            } else if command == "_error" {
                let desc = values.count > 3
                    ? (values[3].objectValue?["description"]?.stringValue ?? "Server returned RTMP _error")
                    : "Server returned RTMP _error"
                handleFailure(desc)
            }
        default:
            break
        }
    }

    private func sendRTMPMessage(
        chunkStreamID: UInt8,
        timestampMs: UInt32,
        messageTypeID: UInt8,
        streamIDOverride: UInt32? = nil,
        payload: Data
    ) {
        let (streamID, chunkSize) = state.withLock { st in
            (streamIDOverride ?? st.messageStreamID, st.localChunkSize)
        }
        let framed = RTMPChunkFramer.frameMessage(
            chunkStreamID: chunkStreamID,
            timestampMs: timestampMs,
            messageTypeID: messageTypeID,
            messageStreamID: streamID,
            payload: payload,
            chunkSize: chunkSize
        )
        sendRaw(framed)
    }

    private func sendRaw(_ data: Data) {
        let conn: NWConnection? = state.withLockUnchecked { st in
            st.pendingSendBytes += data.count
            return st.connection
        }
        guard let conn else {
            state.withLock { $0.pendingSendBytes = max(0, $0.pendingSendBytes - data.count) }
            return
        }
        let count = data.count
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.state.withLock { st in
                st.pendingSendBytes = max(0, st.pendingSendBytes - count)
            }
            if let error {
                self.handleFailure("Socket write error: \(error.localizedDescription)")
            }
        })
    }

    private func handleFailure(_ message: String) {
        let cb: (@Sendable (Event) -> Void)? = state.withLockUnchecked { st in
            guard st.connection != nil else { return nil }
            st.isPublishing = false
            let existing = st.connection
            st.connection = nil
            existing?.stateUpdateHandler = nil
            existing?.cancel()
            return st.onEvent
        }
        cb?(.failed(message))
    }

    private func handleDisconnect(_ message: String) {
        let cb: (@Sendable (Event) -> Void)? = state.withLockUnchecked { st in
            guard st.connection != nil else { return nil }
            st.isPublishing = false
            let existing = st.connection
            st.connection = nil
            existing?.stateUpdateHandler = nil
            existing?.cancel()
            return st.onEvent
        }
        cb?(.disconnected(message))
    }
}
