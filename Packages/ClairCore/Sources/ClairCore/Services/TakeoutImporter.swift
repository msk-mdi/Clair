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
        let lines = text.components(separatedBy: .newlines)
        var channels: [ImportedChannel] = []
        var seen = Set<String>()

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let fields = parseCSVLine(trimmed)
            guard fields.count >= 3 else { continue }

            let channelId = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let channelTitle = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)

            // Also skips the header row, whose text depends on the account's language.
            guard isChannelId(channelId), seen.insert(channelId).inserted else { continue }
            channels.append(ImportedChannel(id: channelId, name: channelTitle.isEmpty ? channelId : channelTitle))
        }
        return channels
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

        var seen = Set<String>()
        return delegate.channels.filter { seen.insert($0.id).inserted }
    }

    /// Generates an OPML 1.1 XML string compatible with YouTube RSS clients (NewPipe, FreeTube, Yattee).
    public static func exportOPML(channels: [ImportedChannel]) -> String {
        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<opml version="1.1">"#,
            #"  <head><title>Clair Subscriptions</title></head>"#,
            #"  <body>"#,
            #"    <outline text="YouTube Subscriptions" title="YouTube Subscriptions">"#
        ]
        for channel in channels {
            let escapedName = xmlEscape(channel.name)
            let escapedId = xmlEscape(channel.id)
            let rssURL = "https://www.youtube.com/feeds/videos.xml?channel_id=\(escapedId)"
            lines.append(#"      <outline text="\#(escapedName)" title="\#(escapedName)" type="rss" xmlUrl="\#(rssURL)"/>"#)
        }
        lines.append(#"    </outline>"#)
        lines.append(#"  </body>"#)
        lines.append(#"</opml>"#)
        return lines.joined(separator: "\n")
    }

    private static func parseCSVLine(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        let chars = Array(line)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        current.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(c)
                }
            } else {
                if c == "\"" {
                    inQuotes = true
                } else if c == "," {
                    result.append(current)
                    current = ""
                } else {
                    current.append(c)
                }
            }
            i += 1
        }
        result.append(current)
        return result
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
