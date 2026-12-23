// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TubeGuide",
    platforms: [
        .macOS(.v14),
        .tvOS(.v17)
    ],
    products: [
        .library(name: "TubeGuideDomain", targets: ["TubeGuideDomain"]),
        .library(name: "TubeGuidePersistence", targets: ["TubeGuidePersistence"]),
        .library(name: "TubeGuideSponsorBlock", targets: ["TubeGuideSponsorBlock"]),
        .library(name: "TubeGuideAuth", targets: ["TubeGuideAuth"]),
        .library(name: "TubeGuideIngestionRSS", targets: ["TubeGuideIngestionRSS"]),
        .library(name: "TubeGuideAudioDSP", targets: ["TubeGuideAudioDSP"]),
        .library(name: "TubeGuideInnerTube", targets: ["TubeGuideInnerTube"]),
        .library(name: "TubeGuideGeminiDecisions", targets: ["TubeGuideGeminiDecisions"]),
        .library(name: "TubeGuideIngestionAPI", targets: ["TubeGuideIngestionAPI"]),
        .library(name: "TubeGuideScheduler", targets: ["TubeGuideScheduler"]),
        .library(name: "TubeGuideCloudSync", targets: ["TubeGuideCloudSync"]),
        .library(name: "TubeGuideTelemetry", targets: ["TubeGuideTelemetry"]),
        .library(name: "TubeGuideRemoteAPI", targets: ["TubeGuideRemoteAPI"]),
        .library(name: "TubeGuideSharedUI", targets: ["TubeGuideSharedUI"]),
        .library(name: "TubeGuideTVPlayerEngine", targets: ["TubeGuideTVPlayerEngine"]),
        .library(name: "TubeGuideTVLogic", targets: ["TubeGuideTVLogic"]),
        .library(name: "TubeGuideMacWebPlayer", targets: ["TubeGuideMacWebPlayer"]),
        .library(name: "TubeGuideMacHistorySync", targets: ["TubeGuideMacHistorySync"]),
        .library(name: "TubeGuideMacGuideGrid", targets: ["TubeGuideMacGuideGrid"]),
        .library(name: "TubeGuideMacHoverHUD", targets: ["TubeGuideMacHoverHUD"]),
        .library(name: "TubeGuideMacThemesSettings", targets: ["TubeGuideMacThemesSettings"]),
        .executable(name: "TubeGuideMac", targets: ["TubeGuideMac"])
    ],
    targets: [
        // MARK: - Wave 0: Shared Domain & Test Support
        .target(
            name: "TubeGuideDomain",
            path: "Packages/TubeGuideCore/Sources/Domain"
        ),
        .target(
            name: "TubeGuideTestSupport",
            dependencies: ["TubeGuideDomain"],
            path: "Packages/TubeGuideCore/Sources/TestSupport"
        ),

        // MARK: - Wave 1: Core Modules
        .target(
            name: "TubeGuidePersistence",
            dependencies: ["TubeGuideDomain"],
            path: "Packages/TubeGuideCore/Sources/Persistence",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "TubeGuideSponsorBlock",
            dependencies: ["TubeGuideDomain"],
            path: "Packages/TubeGuideCore/Sources/SponsorBlock"
        ),
        .target(
            name: "TubeGuideAuth",
            dependencies: ["TubeGuideDomain"],
            path: "Packages/TubeGuideCore/Sources/Auth"
        ),
        .target(
            name: "TubeGuideIngestionRSS",
            dependencies: ["TubeGuideDomain"],
            path: "Packages/TubeGuideCore/Sources/IngestionRSS"
        ),
        .target(
            name: "TubeGuideAtomics",
            path: "Packages/TubeGuideCore/Sources/Atomics",
            publicHeadersPath: "include"
        ),
        .target(
            name: "TubeGuideAudioDSP",
            dependencies: ["TubeGuideDomain", "TubeGuideAtomics"],
            path: "Packages/TubeGuideCore/Sources/AudioDSP"
        ),
        .target(
            name: "TubeGuideInnerTube",
            dependencies: ["TubeGuideDomain"],
            path: "Packages/TubeGuideCore/Sources/InnerTube"
        ),
        .target(
            name: "TubeGuideGeminiDecisions",
            dependencies: ["TubeGuideDomain"],
            path: "Packages/TubeGuideCore/Sources/GeminiDecisions"
        ),

        // MARK: - Wave 2: Engine Modules
        .target(
            name: "TubeGuideIngestionAPI",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuideAuth"
            ],
            path: "Packages/TubeGuideCore/Sources/IngestionAPI"
        ),
        .target(
            name: "TubeGuideScheduler",
            dependencies: [
                "TubeGuideDomain"
            ],
            path: "Packages/TubeGuideCore/Sources/Scheduler"
        ),
        .target(
            name: "TubeGuideCloudSync",
            dependencies: [
                "TubeGuideDomain"
            ],
            path: "Packages/TubeGuideCore/Sources/CloudSync"
        ),
        .target(
            name: "TubeGuideTelemetry",
            dependencies: [
                "TubeGuideDomain"
            ],
            path: "Packages/TubeGuideCore/Sources/Telemetry"
        ),
        .target(
            name: "TubeGuideRemoteAPI",
            dependencies: [
                "TubeGuideDomain"
            ],
            path: "Packages/TubeGuideCore/Sources/RemoteAPI"
        ),

        // MARK: - Wave 3 & Shared UI
        .target(
            name: "TubeGuideSharedUI",
            dependencies: [
                "TubeGuideDomain"
            ],
            path: "Apps/SharedUI/Sources",
            resources: [
                .process("Resources")
            ]
        ),
        .target(
            name: "TubeGuideTVPlayerEngine",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuideAudioDSP"
            ],
            path: "Apps/TubeGuideTV/Sources/PlayerEngine"
        ),
        .target(
            name: "TubeGuideTVLogic",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuideCloudSync"
            ],
            path: "Apps/TubeGuideTV/Sources/TVLogic"
        ),
        .target(
            name: "TubeGuideMacWebPlayer",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuideAudioDSP"
            ],
            path: "Apps/TubeGuideMac/Sources/WebPlayer"
        ),
        .target(
            name: "TubeGuideMacHistorySync",
            dependencies: [
                "TubeGuideDomain"
            ],
            path: "Apps/TubeGuideMac/Sources/HistorySync"
        ),

        // MARK: - Wave 4: macOS UI Modules & Executable Shell
        .target(
            name: "TubeGuideMacGuideGrid",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuideSharedUI"
            ],
            path: "Apps/TubeGuideMac/Sources/GuideGridUI"
        ),
        .target(
            name: "TubeGuideMacHoverHUD",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuideSharedUI",
                "TubeGuideMacWebPlayer"
            ],
            path: "Apps/TubeGuideMac/Sources/HoverHUD"
        ),
        .target(
            name: "TubeGuideMacThemesSettings",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuideSharedUI",
                "TubeGuideMacWebPlayer",
                "TubeGuideMacHistorySync"
            ],
            path: "Apps/TubeGuideMac/Sources/ThemesSettings"
        ),
        .executableTarget(
            name: "TubeGuideMac",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuidePersistence",
                "TubeGuideSponsorBlock",
                "TubeGuideAuth",
                "TubeGuideIngestionRSS",
                "TubeGuideAudioDSP",
                "TubeGuideIngestionAPI",
                "TubeGuideGeminiDecisions",
                "TubeGuideScheduler",
                "TubeGuideCloudSync",
                "TubeGuideTelemetry",
                "TubeGuideRemoteAPI",
                "TubeGuideSharedUI",
                "TubeGuideMacWebPlayer",
                "TubeGuideMacHistorySync",
                "TubeGuideMacGuideGrid",
                "TubeGuideMacHoverHUD",
                "TubeGuideMacThemesSettings"
            ],
            path: "Apps/TubeGuideMac/Sources/App"
        ),

        // MARK: - Test Targets (1-to-1 per work unit)
        .testTarget(
            name: "DomainTests",
            dependencies: ["TubeGuideDomain", "TubeGuideTestSupport"],
            path: "Tests/DomainTests"
        ),
        .testTarget(
            name: "PersistenceTests",
            dependencies: ["TubeGuideDomain", "TubeGuidePersistence", "TubeGuideTestSupport"],
            path: "Tests/PersistenceTests"
        ),
        .testTarget(
            name: "SponsorBlockTests",
            dependencies: ["TubeGuideDomain", "TubeGuideSponsorBlock", "TubeGuideTestSupport"],
            path: "Tests/SponsorBlockTests"
        ),
        .testTarget(
            name: "AuthMacTests",
            dependencies: ["TubeGuideDomain", "TubeGuideAuth", "TubeGuideTestSupport"],
            path: "Tests/AuthMacTests"
        ),
        .testTarget(
            name: "AuthTVTests",
            dependencies: ["TubeGuideDomain", "TubeGuideAuth", "TubeGuideTestSupport"],
            path: "Tests/AuthTVTests"
        ),
        .testTarget(
            name: "InnerTubeTests",
            dependencies: ["TubeGuideDomain", "TubeGuideInnerTube", "TubeGuideTelemetry", "TubeGuideTestSupport"],
            path: "Tests/InnerTubeTests"
        ),
        .testTarget(
            name: "GeminiDecisionsTests",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuidePersistence",
                "TubeGuideAuth",
                "TubeGuideCloudSync",
                "TubeGuideGeminiDecisions",
                "TubeGuideTestSupport"
            ],
            path: "Tests/GeminiDecisionsTests"
        ),
        .testTarget(
            name: "TVPlayerEngineTests",
            dependencies: ["TubeGuideDomain", "TubeGuideAudioDSP", "TubeGuideTVPlayerEngine"],
            path: "Tests/TVPlayerEngineTests"
        ),
        .testTarget(
            name: "TVAppLogicTests",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuidePersistence",
                "TubeGuideCloudSync",
                "TubeGuideScheduler",
                "TubeGuideTVLogic",
                "TubeGuideTestSupport"
            ],
            path: "Tests/TVAppLogicTests"
        ),
        .testTarget(
            name: "IngestionRSSTests",
            dependencies: ["TubeGuideDomain", "TubeGuideIngestionRSS", "TubeGuideTestSupport"],
            path: "Tests/IngestionRSSTests"
        ),
        .testTarget(
            name: "AudioDSPTests",
            dependencies: ["TubeGuideDomain", "TubeGuideAudioDSP", "TubeGuideTestSupport"],
            path: "Tests/AudioDSPTests"
        ),
        .testTarget(
            name: "IngestionAPITests",
            dependencies: ["TubeGuideDomain", "TubeGuidePersistence", "TubeGuideAuth", "TubeGuideIngestionAPI", "TubeGuideTestSupport"],
            path: "Tests/IngestionAPITests"
        ),
        .testTarget(
            name: "SchedulerTests",
            dependencies: ["TubeGuideDomain", "TubeGuidePersistence", "TubeGuideSponsorBlock", "TubeGuideScheduler", "TubeGuideTestSupport"],
            path: "Tests/SchedulerTests"
        ),
        .testTarget(
            name: "CloudSyncTests",
            dependencies: ["TubeGuideDomain", "TubeGuidePersistence", "TubeGuideCloudSync", "TubeGuideTestSupport"],
            path: "Tests/CloudSyncTests"
        ),
        .testTarget(
            name: "TelemetryTests",
            dependencies: ["TubeGuideDomain", "TubeGuidePersistence", "TubeGuideTelemetry", "TubeGuideTestSupport"],
            path: "Tests/TelemetryTests"
        ),
        .testTarget(
            name: "RemoteAPITests",
            dependencies: ["TubeGuideDomain", "TubeGuideRemoteAPI", "TubeGuideTestSupport"],
            path: "Tests/RemoteAPITests"
        ),
        .testTarget(
            name: "SharedUITests",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuidePersistence",
                "TubeGuideSponsorBlock",
                "TubeGuideScheduler",
                "TubeGuideAudioDSP",
                "TubeGuideSharedUI",
                "TubeGuideTestSupport"
            ],
            path: "Tests/SharedUITests"
        ),
        .testTarget(
            name: "MacWebPlayerTests",
            dependencies: ["TubeGuideDomain", "TubeGuideSponsorBlock", "TubeGuideAudioDSP", "TubeGuideMacWebPlayer", "TubeGuideTestSupport"],
            path: "Tests/MacWebPlayerTests"
        ),
        .testTarget(
            name: "MacHistorySyncTests",
            dependencies: ["TubeGuideDomain", "TubeGuidePersistence", "TubeGuideAuth", "TubeGuideMacHistorySync", "TubeGuideTestSupport"],
            path: "Tests/MacHistorySyncTests"
        ),
        .testTarget(
            name: "MacGuideGridTests",
            dependencies: ["TubeGuideDomain", "TubeGuideSharedUI", "TubeGuideMacGuideGrid", "TubeGuideTestSupport"],
            path: "Tests/MacGuideGridTests"
        ),
        .testTarget(
            name: "MacHoverHUDTests",
            dependencies: ["TubeGuideDomain", "TubeGuideSharedUI", "TubeGuideMacWebPlayer", "TubeGuideMacHoverHUD", "TubeGuideTestSupport"],
            path: "Tests/MacHoverHUDTests"
        ),
        .testTarget(
            name: "MacThemesSettingsTests",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuidePersistence",
                "TubeGuideSharedUI",
                "TubeGuideMacWebPlayer",
                "TubeGuideMacHistorySync",
                "TubeGuideMacThemesSettings",
                "TubeGuideTestSupport"
            ],
            path: "Tests/MacThemesSettingsTests"
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: [
                "TubeGuideDomain",
                "TubeGuidePersistence",
                "TubeGuideSponsorBlock",
                "TubeGuideAuth",
                "TubeGuideIngestionRSS",
                "TubeGuideAudioDSP",
                "TubeGuideIngestionAPI",
                "TubeGuideGeminiDecisions",
                "TubeGuideScheduler",
                "TubeGuideCloudSync",
                "TubeGuideTelemetry",
                "TubeGuideRemoteAPI",
                "TubeGuideSharedUI",
                "TubeGuideMacWebPlayer",
                "TubeGuideMacHistorySync",
                "TubeGuideMacGuideGrid",
                "TubeGuideMacHoverHUD",
                "TubeGuideMacThemesSettings",
                "TubeGuideTestSupport"
            ],
            path: "Tests/IntegrationTests"
        )
    ]
)
