import Foundation

public struct InnerTubeClientProfile: Sendable {
    public let clientName: String
    public let clientVersion: String
    public let clientHeaderID: String
    public let userAgent: String
    public let deviceMake: String?
    public let deviceModel: String?
    public let osName: String?
    public let osVersion: String?
    public let androidSdkVersion: Int?
    public let isWebClient: Bool
    public let embedURL: String?
    /// Whether `/player` requests carry the session visitorData. ANDROID must not: with visitorData YouTube
    /// omits the progressive itag=18 stream, the only one that stays readable past the first minute without a PO token.
    public let sendsVisitorDataToPlayer: Bool

    public init(
        clientName: String,
        clientVersion: String,
        clientHeaderID: String,
        userAgent: String,
        deviceMake: String? = nil,
        deviceModel: String? = nil,
        osName: String? = nil,
        osVersion: String? = nil,
        androidSdkVersion: Int? = nil,
        isWebClient: Bool = false,
        embedURL: String? = nil,
        sendsVisitorDataToPlayer: Bool = true
    ) {
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.clientHeaderID = clientHeaderID
        self.userAgent = userAgent
        self.deviceMake = deviceMake
        self.deviceModel = deviceModel
        self.osName = osName
        self.osVersion = osVersion
        self.androidSdkVersion = androidSdkVersion
        self.isWebClient = isWebClient
        self.embedURL = embedURL
        self.sendsVisitorDataToPlayer = sendsVisitorDataToPlayer
    }

    public static let ios = InnerTubeClientProfile(
        clientName: "IOS",
        clientVersion: "20.11.6",
        clientHeaderID: "5",
        userAgent: "com.google.ios.youtube/20.11.6 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        deviceMake: "Apple",
        deviceModel: "iPhone16,2",
        osName: "iPhone",
        osVersion: "18.3.2.22D82"
    )

    /// Primary: its HLS and adaptive URLs stay readable to the end without a GVS PO token.
    /// Requires visitorData: without it YouTube answers "Sign in to confirm you're not a bot" or HTTP 400.
    public static let visionOS = InnerTubeClientProfile(
        clientName: "VISIONOS",
        clientVersion: "0.1",
        clientHeaderID: "101",
        userAgent: "com.google.visionos.youtube/0.1",
        deviceMake: "Apple",
        deviceModel: "RealityDevice14,1",
        osName: "visionOS",
        osVersion: "26.4.1"
    )

    /// Fallback: for some videos its progressive itag=18 URLs stay readable past the first minute without a GVS PO token
    /// (ANDROID_VR / IOS adaptive and progressive URLs now 403 beyond roughly the first minute of media).
    public static let android = InnerTubeClientProfile(
        clientName: "ANDROID",
        clientVersion: "20.10.38",
        clientHeaderID: "3",
        userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
        osName: "Android",
        osVersion: "11",
        androidSdkVersion: 30,
        sendsVisitorDataToPlayer: false
    )

    public static let androidVR = InnerTubeClientProfile(
        clientName: "ANDROID_VR",
        clientVersion: "1.65.10",
        clientHeaderID: "28",
        userAgent: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
        deviceMake: "Oculus",
        deviceModel: "Quest 3",
        osName: "Android",
        osVersion: "12L",
        androidSdkVersion: 32
    )

    public static let tvEmbedded = InnerTubeClientProfile(
        clientName: "TVHTML5_SIMPLY_EMBEDDED_PLAYER",
        clientVersion: "2.0",
        clientHeaderID: "85",
        userAgent: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version",
        isWebClient: true,
        embedURL: "https://www.youtube.com/"
    )

    public static let web = InnerTubeClientProfile(
        clientName: "WEB",
        clientVersion: "2.20260401.00.00",
        clientHeaderID: "1",
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15",
        isWebClient: true
    )

    public func contextDictionary(hl: String = "en", gl: String = "US", visitorData: String? = nil) -> [String: Any] {
        var client: [String: Any] = [
            "clientName": clientName,
            "clientVersion": clientVersion,
            "hl": hl,
            "gl": gl
        ]
        if let deviceMake { client["deviceMake"] = deviceMake }
        if let deviceModel { client["deviceModel"] = deviceModel }
        if let osName { client["osName"] = osName }
        if let osVersion { client["osVersion"] = osVersion }
        if let androidSdkVersion { client["androidSdkVersion"] = androidSdkVersion }
        if let visitorData, !visitorData.isEmpty { client["visitorData"] = visitorData }

        var context: [String: Any] = ["client": client]
        if let embedURL {
            context["thirdParty"] = ["embedUrl": embedURL]
        }
        return context
    }

    public func headers(visitorData: String? = nil) -> [String: String] {
        var result: [String: String] = [
            "Content-Type": "application/json",
            "User-Agent": userAgent,
            "X-YouTube-Client-Name": clientHeaderID,
            "X-YouTube-Client-Version": clientVersion,
            "Accept-Language": "en-US,en;q=0.9"
        ]
        if isWebClient {
            result["Origin"] = "https://www.youtube.com"
            result["Referer"] = "https://www.youtube.com/"
        }
        if let visitorData, !visitorData.isEmpty {
            result["X-Goog-Visitor-Id"] = visitorData
        }
        return result
    }
}
