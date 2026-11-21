import CoreMedia
import Foundation

enum FourCC {
    /// Renders a FourCharCode such as 'hvc1' as a printable string; non-printable bytes become '.'.
    static func string(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(bytes.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." })
    }
}
