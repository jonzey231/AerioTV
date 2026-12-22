// Random bytes for the pairing code. SystemRandomNumberGenerator is getrandom on Linux.
public typealias OSStatus = Int32
public let errSecSuccess: OSStatus = 0
public let kSecRandomDefault: Int? = nil

public func SecRandomCopyBytes(_ rnd: Int?, _ count: Int, _ bytes: UnsafeMutableRawPointer) -> OSStatus {
    var random = SystemRandomNumberGenerator()
    for i in 0..<count { bytes.storeBytes(of: random.next(), toByteOffset: i, as: UInt8.self) }
    return errSecSuccess
}
