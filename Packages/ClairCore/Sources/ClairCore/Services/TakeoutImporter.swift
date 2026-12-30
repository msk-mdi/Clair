import Foundation

public enum TakeoutImporter {
    /// Auto-detects Google Takeout CSV or OPML XML and returns deduplicated channels.
    public static func parse(data: Data) -> [ImportedChannel] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") || trimmed.contains("<opml") || trimmed.contains("<outline") {
            return parseOPML(data: data)
        }
        return parseCSV(text: text)
    }

    /// Parses Google Takeout `subscriptions.csv` (RFC-4180 compliant for quoted commas/quotes).
    public static func parseCSV(text: String) -> [ImportedChannel] {
        text.components(separatedBy: .newlines).compactMap { line -> ImportedChannel? in
            let fields = parseCSVLine(line).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            // Also skips the header row, whose text depends on the account's language.
            guard fields.count >= 3, isChannelId(fields[0]) else { return nil }
            return ImportedChannel(id: fields[0], name: fields[2].isEmpty ? fields[0] : fields[2])
        }
        .uniqued(by: \.id)
    }

    /// `UC` followed by 22 URL-safe base64 characters.
    private static func isChannelId(_ text: String) -> Bool {
        text.range(of: "^UC[A-Za-z0-9_-]{22}$", options: .regularExpression) != nil
    }

    /// Parses OPML XML (`<outline xmlUrl="...channel_id=UC..." text="..."/>`).
    public static func parseOPML(data: Data) -> [ImportedChannel] {
        let delegate = OPMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.channels.uniqued(by: \.id)
    }

    /// Generates an OPML 1.1 XML string compatible with YouTube RSS clients (NewPipe, FreeTube, Yattee).
    public static func exportOPML(channels: [ImportedChannel]) -> String {
        let outlines = channels.map { channel in
            let name = xmlEscape(channel.name)
            let rssURL = "https://www.youtube.com/feeds/videos.xml?channel_id=\(xmlEscape(channel.id))"
            return #"      <outline text="\#(name)" title="\#(name)" type="rss" xmlUrl="\#(rssURL)"/>"# + "\n"
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="1.1">
          <head><title>Clair Subscriptions</title></head>
          <body>
            <outline text="YouTube Subscriptions" title="YouTube Subscriptions">
        \(outlines.joined())    </outline>
          </body>
        </opml>
        """
    }

    private static func parseCSVLine(_ line: String) -> [String] {
        var fields = [""]
        var inQuotes = false
        var previous: Character?
        for character in line {
            if character == "\"" {
                // A quote right after a closing one is an escaped quote.
                if !inQuotes, previous == "\"" { fields[fields.count - 1].append(character) }
                inQuotes.toggle()
            } else if character == ",", !inQuotes {
                fields.append("")
            } else {
                fields[fields.count - 1].append(character)
            }
            previous = character
        }
        return fields
    }

    private static func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

private final class OPMLParserDelegate: NSObject, XMLParserDelegate {
    var channels: [ImportedChannel] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard elementName.lowercased() == "outline",
              let xmlUrl = attributeDict["xmlUrl"] ?? attributeDict["xmlurl"],
              let components = URLComponents(string: xmlUrl),
              let channelId = components.queryItems?.first(where: { $0.name == "channel_id" })?.value,
              !channelId.isEmpty else {
            return
        }
        let name = attributeDict["title"] ?? attributeDict["text"] ?? channelId
        channels.append(ImportedChannel(id: channelId, name: name))
    }
}
