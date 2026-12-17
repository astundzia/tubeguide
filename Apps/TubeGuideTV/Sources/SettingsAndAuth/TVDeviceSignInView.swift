import SwiftUI
import TubeGuideAuth
import TubeGuideDomain
import TubeGuideSharedUI

/// Zero-keyboard tvOS Google OAuth 2.0 Device-Code onboarding screen (Section 8.1):
/// displays an `48 pt` monospaced 8-character activation code, a crisp CoreImage QR code
/// (`QRCodeGenerator`), live polling telemetry, and private iCloud CloudKit sync readiness.
public struct TVDeviceSignInView: View {
    public let deviceCode: TVDeviceCodeResponse?
    public let pollStatus: TVDevicePollStatus?
    public let isLoadingCode: Bool
    public let errorMessage: String?
    public let hasConfiguredOAuthClient: Bool
    public let iCloudAvailable: Bool
    public let onRequestNewCode: () -> Void

    private static let horizontalSafeInset: CGFloat = 60
    private static let verticalSafeInset: CGFloat = 90

    public init(
        deviceCode: TVDeviceCodeResponse?,
        pollStatus: TVDevicePollStatus?,
        isLoadingCode: Bool,
        errorMessage: String?,
        hasConfiguredOAuthClient: Bool,
        iCloudAvailable: Bool,
        onRequestNewCode: @escaping () -> Void
    ) {
        self.deviceCode = deviceCode
        self.pollStatus = pollStatus
        self.isLoadingCode = isLoadingCode
        self.errorMessage = errorMessage
        self.hasConfiguredOAuthClient = hasConfiguredOAuthClient
        self.iCloudAvailable = iCloudAvailable
        self.onRequestNewCode = onRequestNewCode
    }

    public var body: some View {
        ZStack {
            BroadcastTheme.surfaceBackground
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 34) {
                headerRow

                HStack(alignment: .center, spacing: 64) {
                    leftInstructionsColumn
                        .frame(maxWidth: .infinity, alignment: .leading)

                    rightQRColumn
                        .frame(width: 440)
                }

                Spacer(minLength: 0)

                footerStatusBar
            }
            .padding(.horizontal, Self.horizontalSafeInset)
            .padding(.vertical, Self.verticalSafeInset)
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center) {
            HStack(spacing: 16) {
                Image(systemName: "tv.fill")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(BroadcastTheme.accentBlue)

                VStack(alignment: .leading, spacing: 4) {
                    Text("TUBEGUIDE FOR APPLE TV")
                        .font(.system(size: 38, weight: .heavy, design: .rounded))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    Text("Zero-Keyboard Google Device Activation")
                        .font(.system(size: 29, weight: .regular))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }
            }

            Spacer()

            iCloudSyncBadge
        }
    }

    private var iCloudSyncBadge: some View {
        HStack(spacing: 12) {
            Image(systemName: iCloudAvailable ? "icloud.and.arrow.down.fill" : "icloud.slash")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(
                    iCloudAvailable
                        ? BroadcastTheme.sponsorColor(for: .sponsor)
                        : BroadcastTheme.premiumGold
                )

            Text(iCloudAvailable ? "iCloud Sync Ready" : "iCloud Offline")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(BroadcastTheme.textPrimary)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(
            Capsule()
                .fill(BroadcastTheme.panelBackground)
        )
        .overlay(
            Capsule()
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
        )
    }

    // MARK: - Left Activation Code Column

    private var leftInstructionsColumn: some View {
        VStack(alignment: .leading, spacing: 28) {
            if !hasConfiguredOAuthClient {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Configure Google TV OAuth Client ID")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(BroadcastTheme.premiumGold)

                    Text("Set TubeGuideOAuthClientID in your Apple TV build configuration or sync it from TubeGuide for macOS via iCloud.")
                        .font(.system(size: 29, weight: .regular))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }
                .padding(32)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(BroadcastTheme.panelBackground)
                )
            } else if let deviceCode {
                VStack(alignment: .leading, spacing: 18) {
                    Text("1. Open on your iPhone, iPad, or Mac:")
                        .font(.system(size: 29, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    Text(deviceCode.verificationURL.absoluteString.replacingOccurrences(of: "https://", with: ""))
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .foregroundStyle(BroadcastTheme.accentBlue)
                        .lineLimit(1)

                    Text("2. Enter this activation code:")
                        .font(.system(size: 29, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .padding(.top, 8)

                    Text(deviceCode.userCode)
                        .font(.system(size: 48, weight: .heavy, design: .monospaced))
                        .tracking(6)
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 36)
                        .padding(.vertical, 24)
                        .background(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(BroadcastTheme.elevatedPanel)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(BroadcastTheme.accentBlue, lineWidth: 3)
                        )
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    ProgressView()
                        .scaleEffect(1.6)
                        .padding(.bottom, 8)

                    Text(isLoadingCode ? "Requesting Google activation code…" : "Ready to start Google Device Sign-In")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                }
                .padding(32)
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(BroadcastTheme.liveRed)
                    Text(errorMessage)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(3)
                }
                .padding(20)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(BroadcastTheme.liveRed.opacity(0.22))
                )
            }

            Button(action: onRequestNewCode) {
                TVSignInButtonLabel(
                    title: deviceCode == nil ? "Start Activation" : "Request New Code",
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
    }

    // MARK: - Right QR Card Column

    private var rightQRColumn: some View {
        VStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 380, height: 380)
                    .shadow(color: Color.black.opacity(0.45), radius: 22, y: 10)

                #if canImport(CoreImage)
                if let deviceCode,
                   let cgImage = QRCodeGenerator.generateCGImage(
                       from: deviceCode.qrActivationURL,
                       scale: 12,
                       correctionLevel: .medium
                   )
                {
                    Image(decorative: cgImage, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 340, height: 340)
                } else {
                    qrPlaceholderView
                }
                #else
                qrPlaceholderView
                #endif
            }

            Text("Scan with iPhone Camera")
                .font(.system(size: 29, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textPrimary)

            Text("Approves YouTube Premium HLS playback & quota-free history sync")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(BroadcastTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
    }

    private var qrPlaceholderView: some View {
        VStack(spacing: 16) {
            Image(systemName: "qrcode")
                .font(.system(size: 110, weight: .light))
                .foregroundStyle(Color.black.opacity(0.25))
            Text(isLoadingCode ? "Generating QR…" : "Waiting for code")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Color.black.opacity(0.55))
        }
    }

    // MARK: - Polling Status Footer

    private var footerStatusBar: some View {
        HStack(spacing: 18) {
            if isPollingActive {
                ProgressView()
            } else {
                Image(systemName: footerIconName)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(footerIconColor)
            }

            Text(pollingStatusText)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textPrimary)

            Spacer()

            Text("Standalone tvOS • Keychain Protected")
                .font(.system(size: 22, weight: .medium, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textMuted)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
        )
    }

    private var isPollingActive: Bool {
        if isLoadingCode { return true }
        switch pollStatus {
        case .pending, .slowDown:
            return true
        default:
            return deviceCode != nil && errorMessage == nil && pollStatus == nil
        }
    }

    private var pollingStatusText: String {
        if isLoadingCode {
            return "Contacting Google OAuth Device endpoint…"
        }
        switch pollStatus {
        case .pending:
            return "Waiting for approval on your phone or Mac…"
        case .slowDown(let interval):
            return "Waiting for approval (polling every \(interval)s)…"
        case .authorized:
            return "Authorized! Loading your Live TV channels…"
        case .accessDenied:
            return "Authorization was denied. Select Request New Code to try again."
        case .expired:
            return "Activation code expired. Select Request New Code to generate a fresh code."
        case nil:
            return deviceCode != nil
                ? "Waiting for approval on your phone or Mac…"
                : "Select Start Activation to sign in with Google."
        }
    }

    private var footerIconName: String {
        switch pollStatus {
        case .authorized:
            return "checkmark.circle.fill"
        case .accessDenied, .expired:
            return "exclamationmark.circle.fill"
        default:
            return "person.badge.key.fill"
        }
    }

    private var footerIconColor: Color {
        switch pollStatus {
        case .authorized:
            return BroadcastTheme.sponsorColor(for: .sponsor)
        case .accessDenied, .expired:
            return BroadcastTheme.liveRed
        default:
            return BroadcastTheme.accentBlue
        }
    }
}

private struct TVSignInButtonLabel: View {
    let title: String
    let systemImage: String

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .bold))
            Text(title)
                .font(.system(size: 29, weight: .bold))
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
        .padding(.horizontal, 36)
        .padding(.vertical, 18)
        .background(
            Capsule()
                .fill(isFocused ? Color.white : BroadcastTheme.accentBlue)
        )
        .overlay(
            Capsule()
                .strokeBorder(isFocused ? Color.white : BroadcastTheme.hairlineBorder, lineWidth: isFocused ? 4 : 2)
        )
        .scaleEffect(isFocused ? 1.05 : 1.0)
        .shadow(color: Color.black.opacity(isFocused ? 0.65 : 0.25), radius: isFocused ? 16 : 6, y: 6)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}
