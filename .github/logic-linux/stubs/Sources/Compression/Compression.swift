// So the playlist parser compiles. Reading a gzipped guide needs a Mac: here it throws.
import Foundation

public enum FilterOperation { case compress, decompress }
public enum Algorithm { case zlib }
public struct NotOnLinux: Error {}

public final class InputFilter {
    public init(_ operation: FilterOperation, using algorithm: Algorithm, bufferCapacity: Int = 65_536,
                readingFrom read: @escaping (Int) throws -> Data?) throws { throw NotOnLinux() }
    public func readData(ofLength count: Int) throws -> Data? { throw NotOnLinux() }
}
