import XCTest
@testable import SynologyChatNative

final class NativeChatAppConfigurationTests: XCTestCase {
    func testReleaseAPIAndPreviewOpenNativeWhileOriginalWrapperStaysIndependent() {
        for id in ["com.costwisegroup.synology-chat-native.api", "com.costwisegroup.synology-chat-native.api-preview"] {
            XCTAssertTrue(NativeChatAppConfiguration.isNativeClient(bundleID: id, arguments: []))
        }
        XCTAssertFalse(NativeChatAppConfiguration.isNativeClient(bundleID: "com.costwisegroup.synology-chat-native", arguments: []))
        XCTAssertFalse(NativeChatAppConfiguration.isNativeClient(bundleID: nil, arguments: []))
        XCTAssertTrue(NativeChatAppConfiguration.isNativeClient(bundleID: nil, arguments: ["--native-preview"]))
    }
    func testOnlyNormalAppAutomaticallyReadsSavedKeychainSession() {
        XCTAssertTrue(NativeChatAppConfiguration.automaticallyRestoresSavedSession(bundleID: "com.costwisegroup.synology-chat-native.api"))
        for id in ["com.costwisegroup.synology-chat-native.api-preview", "com.costwisegroup.synology-chat-native", "other"] {
            XCTAssertFalse(NativeChatAppConfiguration.automaticallyRestoresSavedSession(bundleID: id))
        }
        XCTAssertFalse(NativeChatAppConfiguration.automaticallyRestoresSavedSession(bundleID: nil))
    }
    func testEveryNativeBuildUsesTheSteadyMessageListAndTheWrapperDoesNot() {
        for id in ["com.costwisegroup.synology-chat-native.api", "com.costwisegroup.synology-chat-native.api-preview"] {
            XCTAssertTrue(NativeChatAppConfiguration.enablesNativeMessageViewport(bundleID: id, arguments: []))
        }
        XCTAssertTrue(NativeChatAppConfiguration.enablesNativeMessageViewport(bundleID: nil, arguments: ["--native-preview"]))
        for id: String? in [nil, "other", "com.costwisegroup.synology-chat-native"] {
            XCTAssertFalse(NativeChatAppConfiguration.enablesNativeMessageViewport(bundleID: id, arguments: []))
        }
    }

    func testOfficialSessionImportIsLimitedToDebugDevelopmentApps() {
        for id: String? in [nil, "com.costwisegroup.synology-chat-native", "com.costwisegroup.synology-chat-native.api-preview", "com.costwisegroup.synology-chat-native.api"] {
            XCTAssertFalse(NativeChatAppConfiguration.allowsOfficialSessionImport(bundleID: id, debugBuild: false))
            XCTAssertEqual(NativeChatAppConfiguration.allowsOfficialSessionImport(bundleID: id, debugBuild: true), id != "com.costwisegroup.synology-chat-native.api")
        }
    }

}
