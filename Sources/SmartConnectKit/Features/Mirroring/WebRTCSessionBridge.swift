import Foundation
import os
import Synchronization
@preconcurrency import WebRTC

// MARK: - SDP filtering

/// Strips `urn:3gpp:video-orientation` (so the phone rotates frames itself) and optionally
/// restricts the video m-line to H.264 payload types (docs/protocol/mirroring.md#pitfalls).
public enum SDPUtils {
    public static func filterVideoOffer(_ sdp: String, preferH264Only: Bool = true) -> String {
        let rawLines = sdp.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let allowedCodecs = preferH264Only ? [" H264/90000"] : [" H264/90000", " H265/90000"]

        let allowedPTs: Set<String> = Set(rawLines.compactMap { line in
            guard line.hasPrefix("a=rtpmap:") else { return nil }
            let rest = String(line.dropFirst("a=rtpmap:".count))
            guard allowedCodecs.contains(where: { rest.contains($0) }) else { return nil }
            return rest.split(separator: " ").first.map(String.init)
        })

        let shouldFilterCodecs = !allowedPTs.isEmpty
        var out: [String] = []
        out.reserveCapacity(rawLines.count)

        for line in rawLines {
            if line.hasPrefix("a=extmap:"), line.contains("urn:3gpp:video-orientation") {
                continue
            }
            if shouldFilterCodecs, line.hasPrefix("m=video ") {
                let parts = line.split(separator: " ").map(String.init)
                if parts.count > 3 {
                    let head = parts[0..<3].joined(separator: " ")
                    let kept = parts[3...].filter { allowedPTs.contains($0) }.joined(separator: " ")
                    out.append(kept.isEmpty ? line : "\(head) \(kept)")
                    continue
                }
            }
            if shouldFilterCodecs,
               let pt = ["a=rtpmap:", "a=fmtp:", "a=rtcp-fb:"].lazy.compactMap({ prefix -> String? in
                   guard line.hasPrefix(prefix) else { return nil }
                   return line.dropFirst(prefix.count).split(separator: " ").first.map(String.init)
               }).first
            {
                if allowedPTs.contains(pt) {
                    out.append(line)
                }
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\r\n")
    }
}

// MARK: - ICE Candidate model

public struct LocalICECandidate: Sendable {
    public let sdp: String
    public let sdpMLineIndex: Int32
    public let sdpMid: String
}

// MARK: - Flexible H.264 Decoder Factory

/// `RTCDefaultVideoDecoderFactory` only advertises Constrained Baseline/High H.264 profiles,
/// causing WebRTC to reject (`m=video 0`) offers that use Baseline (`4200xx`), Main (`4d00xx`),
/// or High (`6400xx`) profiles even though VideoToolbox (`RTCVideoDecoderH264`) decodes them all.
private final class FlexibleH264DecoderFactory: NSObject, RTCVideoDecoderFactory {
    private let base = RTCDefaultVideoDecoderFactory()

    func createDecoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoDecoder)? {
        if info.name.caseInsensitiveCompare("H264") == .orderedSame {
            return RTCVideoDecoderH264()
        }
        return base.createDecoder(info)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        var codecs = base.supportedCodecs()
        let profiles = ["42e01f", "42001f", "4d001f", "640c1f", "64001f"]
        let packetizationModes = ["1", "0"]
        for profile in profiles {
            for mode in packetizationModes {
                let candidate = RTCVideoCodecInfo(
                    name: "H264",
                    parameters: [
                        "profile-level-id": profile,
                        "level-asymmetry-allowed": "1",
                        "packetization-mode": mode,
                    ]
                )
                if !codecs.contains(where: { $0.isEqual(to: candidate) }) {
                    codecs.append(candidate)
                }
            }
        }
        return codecs
    }
}

// MARK: - WebRTC Session Bridge

/// Bridges Objective-C `WebRTC.RTCPeerConnection` into Swift 6 structured concurrency.
///
/// `@unchecked Sendable` is strictly required here to wrap Objective-C WebRTC types; all mutable
/// bridge state is protected by `Synchronization.Mutex`.
public final class WebRTCSessionBridge: NSObject, @unchecked Sendable {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: FlexibleH264DecoderFactory()
        )
    }()

    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "WebRTC")

    private struct State {
        var peerConnection: RTCPeerConnection?
        var videoTrack: RTCVideoTrack?
        var renderers: [ObjectIdentifier: any RTCVideoRenderer] = [:]
        var allowedHosts: Set<String>
        var closed = false
    }

    private let state: Mutex<State>
    private let candidateContinuation: AsyncStream<LocalICECandidate>.Continuation
    public let localCandidates: AsyncStream<LocalICECandidate>

    public init(allowedLocalAddresses: [String]) {
        var captured: AsyncStream<LocalICECandidate>.Continuation!
        localCandidates = AsyncStream { captured = $0 }
        candidateContinuation = captured
        let normalized = allowedLocalAddresses.map { addr in
            let noZone = addr.components(separatedBy: "%").first ?? addr
            if noZone.lowercased().hasPrefix("::ffff:") {
                return String(noZone.dropFirst("::ffff:".count))
            }
            return noZone
        }
        let ipv4Only = normalized.filter { !$0.contains(":") }
        let effectiveAllowed = ipv4Only.isEmpty ? NetworkInterfaces.lanIPv4Addresses() : ipv4Only
        Self.logger.notice("WebRTC init allowedHosts=\(effectiveAllowed, privacy: .public)")
        state = Mutex(State(allowedHosts: Set(effectiveAllowed)))
        super.init()

        let config = RTCConfiguration()
        config.iceServers = [] // Host candidates only, no STUN/TURN.
        config.iceTransportPolicy = .all
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.tcpCandidatePolicy = .disabled
        config.continualGatheringPolicy = .gatherContinually

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let pc = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self)
        state.withLock { $0.peerConnection = pc }
    }

    /// Processes a remote SDP offer and produces the local SDP answer.
    public func handleOffer(_ rawOfferSDP: String, preferH264Only: Bool = true) async throws(TransportError) -> String {
        guard let pc = state.withLock({ $0.peerConnection }) else {
            throw .closed
        }
        let filteredOffer = SDPUtils.filterVideoOffer(rawOfferSDP, preferH264Only: preferH264Only)
        Self.logger.notice("Filtered Offer summary:\n\(Self.sdpSummary(filteredOffer), privacy: .public)")
        let offer = RTCSessionDescription(type: .offer, sdp: filteredOffer)

        try await setRemoteDescription(offer, on: pc)
        let answer = try await createAnswer(on: pc)
        try await setLocalDescription(answer, on: pc)
        Self.logger.notice("Local Answer summary:\n\(Self.sdpSummary(answer.sdp), privacy: .public)")
        return answer.sdp
    }

    private static func sdpSummary(_ sdp: String) -> String {
        sdp.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .filter { line in
                line.hasPrefix("m=")
                    || line.hasPrefix("a=rtpmap:")
                    || line.hasPrefix("a=fmtp:")
                    || line.hasPrefix("a=setup:")
                    || line.hasPrefix("a=mid:")
                    || line == "a=sendonly"
                    || line == "a=recvonly"
                    || line == "a=sendrecv"
                    || line == "a=inactive"
            }
            .joined(separator: "\n")
    }

    public func addRemoteCandidate(sdp: String, sdpMLineIndex: Int32, sdpMid: String?) {
        let normalizedSDP = sdp.hasPrefix("a=") ? String(sdp.dropFirst(2)) : sdp
        Self.logger.notice("Adding remote ICE candidate [\(sdpMLineIndex, privacy: .public)]: \(normalizedSDP, privacy: .public)")
        let candidate = RTCIceCandidate(sdp: normalizedSDP, sdpMLineIndex: sdpMLineIndex, sdpMid: sdpMid)
        let pc = state.withLock { $0.peerConnection }
        pc?.add(candidate) { error in
            if let error {
                Self.logger.error("addRemoteCandidate failed: \(error, privacy: .public)")
            }
        }
    }

    public func attachRenderer(_ renderer: any RTCVideoRenderer) {
        let id = ObjectIdentifier(renderer as AnyObject)
        let track: RTCVideoTrack? = state.withLock { st in
            st.renderers[id] = renderer
            return st.videoTrack
        }
        track?.add(renderer)
    }

    public func detachRenderer(_ renderer: any RTCVideoRenderer) {
        let id = ObjectIdentifier(renderer as AnyObject)
        let track: RTCVideoTrack? = state.withLock { st in
            st.renderers[id] = nil
            return st.videoTrack
        }
        track?.remove(renderer)
    }

    public func close() {
        let (pc, track, renderers) = state.withLock { st -> (RTCPeerConnection?, RTCVideoTrack?, [any RTCVideoRenderer]) in
            st.closed = true
            let pc = st.peerConnection
            let track = st.videoTrack
            let renderers = Array(st.renderers.values)
            st.peerConnection = nil
            st.videoTrack = nil
            st.renderers.removeAll()
            return (pc, track, renderers)
        }
        for renderer in renderers {
            track?.remove(renderer)
        }
        pc?.close()
        candidateContinuation.finish()
    }

    // MARK: Async wrappers over completion-handler WebRTC APIs

    private func setRemoteDescription(_ desc: RTCSessionDescription, on pc: RTCPeerConnection) async throws(TransportError) {
        let result: Result<Void, TransportError> = await withCheckedContinuation { cont in
            pc.setRemoteDescription(desc) { error in
                cont.resume(returning: error.map { .failure(.connectionFailed("setRemoteDescription: \($0)")) } ?? .success(()))
            }
        }
        try result.get()
    }

    private func createAnswer(on pc: RTCPeerConnection) async throws(TransportError) -> RTCSessionDescription {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let result: Result<RTCSessionDescription, TransportError> = await withCheckedContinuation { cont in
            pc.answer(for: constraints) { sdp, error in
                if let error {
                    cont.resume(returning: .failure(.connectionFailed("createAnswer: \(error)")))
                } else if let sdp {
                    cont.resume(returning: .success(sdp))
                } else {
                    cont.resume(returning: .failure(.connectionFailed("createAnswer returned nil")))
                }
            }
        }
        return try result.get()
    }

    private func setLocalDescription(_ desc: RTCSessionDescription, on pc: RTCPeerConnection) async throws(TransportError) {
        let result: Result<Void, TransportError> = await withCheckedContinuation { cont in
            pc.setLocalDescription(desc) { error in
                cont.resume(returning: error.map { .failure(.connectionFailed("setLocalDescription: \($0)")) } ?? .success(()))
            }
        }
        try result.get()
    }
}

// MARK: - RTCPeerConnectionDelegate

extension WebRTCSessionBridge: RTCPeerConnectionDelegate {
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let track = stream.videoTracks.first {
            registerVideoTrack(track)
        }
    }
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Self.logger.notice("ICE connection state: \(newState.rawValue, privacy: .public)")
    }
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        Self.logger.notice("ICE gathering state: \(newState.rawValue, privacy: .public)")
    }
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Self.logger.notice("Generated local ICE candidate: \(candidate.sdp, privacy: .public)")
        // Filter host candidates to only reachable LAN IPv4 addresses (mirroring.md pitfall #4).
        let allowed = state.withLock { $0.allowedHosts }
        if !allowed.isEmpty {
            let parts = candidate.sdp.split(separator: " ")
            // Format: candidate:<foundation> <component> <protocol> <priority> <ip> <port> typ <type> ...
            if parts.count >= 5 {
                let ip = String(parts[4])
                if !allowed.contains(ip) {
                    Self.logger.notice("Dropped local ICE candidate IP \(ip, privacy: .public) (allowed: \(allowed, privacy: .public))")
                    return
                }
            }
        }
        Self.logger.notice("Yielding local ICE candidate: \(candidate.sdp, privacy: .public)")
        candidateContinuation.yield(LocalICECandidate(
            sdp: candidate.sdp,
            sdpMLineIndex: candidate.sdpMLineIndex,
            sdpMid: candidate.sdpMid ?? "0"
        ))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        guard let track = rtpReceiver.track as? RTCVideoTrack else { return }
        registerVideoTrack(track)
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        guard let track = transceiver.receiver.track as? RTCVideoTrack else { return }
        registerVideoTrack(track)
    }

    private func registerVideoTrack(_ track: RTCVideoTrack) {
        Self.logger.notice("Attached remote RTCVideoTrack \(track.trackId, privacy: .public)")
        let renderers = state.withLock { st -> [any RTCVideoRenderer] in
            if st.videoTrack === track { return [] }
            st.videoTrack = track
            return Array(st.renderers.values)
        }
        for renderer in renderers {
            track.add(renderer)
        }
    }
}
