import Foundation

/// The media server setup as the Dispatcharr Sync wire object and back (schema section 4.14).
/// `DsyncLocal` calls these. Foundation only, beside the pure `DsyncJSON`.
enum MediaSyncWire {
    static func doc(_ o: DsyncObject) -> SharedSetup.Doc {
        guard let data = DsyncJSONEncoder.encode(o).data(using: .utf8),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? SharedSetup.Doc else { return [:] }
        return doc
    }

    static func object(_ doc: SharedSetup.Doc) -> DsyncObject? {
        guard JSONSerialization.isValidJSONObject(doc),
              let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return DsyncJSONParser.parseObject(text)
    }
}
