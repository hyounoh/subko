import CryptoKit
import Foundation

/// 같은 파일을 다시 넣었는지 알아보기 위한 지문.
/// 대용량 파일 전체를 읽지 않도록 앞뒤 1MB와 크기·수정 시각만 쓴다.
public enum Fingerprint {
    public static func hex(of data: Data, length: Int = 16) -> String {
        String(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(length))
    }

    public static func of(file url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let window: UInt64 = 1 << 20
        var hasher = SHA256()
        hasher.update(data: try handle.read(upToCount: Int(window)) ?? Data())
        if size > window * 2 {
            try handle.seek(toOffset: size - window)
            hasher.update(data: try handle.read(upToCount: Int(window)) ?? Data())
        }
        hasher.update(data: Data("\(size):\(Int(modified))".utf8))
        return String(hasher.finalize().map { String(format: "%02x", $0) }.joined().prefix(20))
    }
}
