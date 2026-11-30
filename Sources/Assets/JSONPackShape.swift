import Foundation

enum JSONPackShape {
    enum Rejection: Error { case malformed, tooLarge }
    static func validate(_ data: Data, maximumTokens: Int) throws {
        var depth = 0
        var tokens = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true }
                else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true; tokens += 1
            case 0x7b, 0x5b:
                depth += 1
                tokens += 1
                guard depth <= 16 else { throw Rejection.malformed }
            case 0x7d, 0x5d:
                depth -= 1
                guard depth >= 0 else { throw Rejection.malformed }
            case 0x2c, 0x3a: tokens += 1
            default: break
            }
            guard tokens <= maximumTokens else { throw Rejection.tooLarge }
        }
        guard depth == 0, !inString, !escaped else { throw Rejection.malformed }
    }
}
