// SPDX-License-Identifier: AGPL-3.0-or-later
// Small stand-ins for the Coda helpers the ported 汽水 code expects.
import CryptoKit
import Foundation

enum MusicProviderError: LocalizedError {
    case storage(Int), missingTrack
    var errorDescription: String? {
        switch self {
        case .storage(let code): return "汽水登录信息保存失败（\(code)）"
        case .missingTrack: return "找不到这首汽水歌曲"
        }
    }
}

/// Stores the 汽水 session in this app's own defaults domain.
final class ProviderCredentialDefaults: @unchecked Sendable {
    static let shared = ProviderCredentialDefaults()
    private let defaults = UserDefaults(suiteName: "com.ethan.kumone.qishui") ?? .standard
    private(set) var lastError: Int?

    func dictionary(forKey key: String) -> [String: Any]? { defaults.dictionary(forKey: key) }

    @discardableResult
    func set(_ value: [String: String], forKey key: String) -> Bool {
        defaults.set(value, forKey: key)
        lastError = nil
        return true
    }

    func removeObject(forKey key: String) {
        defaults.removeObject(forKey: key)
        lastError = nil
    }
}

enum AudioQualityCheck {
    static func bitrateBPS(_ value: Double) -> Double? {
        guard value.isFinite, value > 0 else { return nil }
        return value < 1000 ? value * 1000 : value
    }

    static func isLossless(_ codec: String) -> Bool {
        ["flac", "alac", "wav", "wave", "pcm", "lpcm", "ape"].contains(codec.lowercased())
    }

    static func isLossy(_ codec: String) -> Bool {
        ["aac", "mp4a", "he-aac", "mp3", "mpeg", "opus", "vorbis", "ogg"].contains(codec.lowercased())
    }

    static func losslessTier(sampleRate: Double, bitDepth: Int) -> AudioQuality {
        sampleRate > 48_000 || bitDepth > 16 ? .hires : .lossless
    }

    /// Coda probes the remote file; Kumone trusts the service's label instead.
    static func remoteTier(url: String, session: URLSession, bitrate: Double?) async -> AudioQuality? { nil }

    static func localTier(url: URL, bitrate: Double?, fallback: AudioQuality) -> AudioQuality? { fallback }
}

extension Data {
    func md5Hex() -> String { Insecure.MD5.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
