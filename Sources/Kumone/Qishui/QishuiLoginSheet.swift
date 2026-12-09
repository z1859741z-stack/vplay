// SPDX-License-Identifier: AGPL-3.0-or-later
// Kumone 汽水: sign in to 汽水音乐 with its QR code (as Coda does) or a pasted cookie.
import CoreImage.CIFilterBuiltins
import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#endif

struct QishuiLoginSheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case qr = "扫码登录"
        case cookie = "Cookie 登录"
        var id: String { rawValue }
    }

    @StateObject private var auth = QishuiMusicAPI()
    @ObservedObject private var library = QishuiLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .qr
    @State private var image: PlatformImage?
    @State private var scanURL: URL?
    @State private var status = "正在获取二维码…"
    @State private var failed = false
    @State private var loginTask: Task<Void, Never>?
    @State private var cookieText = ""
    @State private var cookieMessage: String?
    @State private var cookieBusy = false

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 6) {
                    Text("登录汽水音乐")
                        .font(.title3.weight(.semibold))
                    Picker("", selection: $mode) {
                        ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 280)
                    .padding(.top, 6)
                }
                .padding(.top, 28)

                switch mode {
                case .qr: qrSection
                case .cookie: cookieSection
                }

                Button("取消") { close() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 20)
            }
            .frame(maxWidth: 360)
            .frame(maxWidth: .infinity)
        }
        .onAppear { if mode == .qr { startQR() } }
        .onDisappear { loginTask?.cancel(); auth.cancelLogin() }
        .onChange(of: mode) { _ in
            loginTask?.cancel()
            auth.cancelLogin()
            if mode == .qr { startQR() }
        }
        .sheet(isPresented: Binding(get: { auth.verificationWebView != nil },
                                    set: { if !$0 { auth.cancelVerification() } })) {
            if let web = auth.verificationWebView {
                QishuiVerificationView(webView: web) { auth.cancelVerification() }
            }
        }
    }

    // MARK: QR

    private var qrSection: some View {
        VStack(spacing: 16) {
            Text("使用已登录的汽水音乐 App 扫码并确认")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white)
                    .frame(width: 208, height: 208)
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 180, height: 180)
                } else {
                    ProgressView()
                }
            }
            Text(status)
                .font(.system(size: 12))
                .foregroundStyle(failed ? Theme.accent : .secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 12) {
                Button("刷新二维码") { startQR() }
                #if os(iOS)
                if image != nil {
                    Button("保存到相册") { saveQR() }
                }
                if let scanURL {
                    Button("在汽水中打开") { UIApplication.shared.open(scanURL) }
                }
                #endif
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            #if os(iOS)
            Text("只有一台手机？把二维码保存到相册（或截图），到汽水音乐 App 的「扫一扫」里从相册识别并确认，再回到这里。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            #endif
        }
    }

    private func startQR() {
        loginTask?.cancel()
        image = nil
        scanURL = nil
        failed = false
        status = "正在获取二维码…"
        loginTask = Task { @MainActor in
            do {
                try await runQR()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                status = error.localizedDescription
            }
        }
    }

    private func runQR() async throws {
        let qr = try await auth.qrCode()
        try Task.checkCancellation()
        guard let decoded = Self.qrImage(qr.scanURL.absoluteString) else { throw QishuiError.invalidResponse }
        image = decoded
        scanURL = qr.scanURL
        status = "等待使用汽水音乐扫码"
        var failures = 0
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 2_500_000_000)
            #if os(iOS)
            // Polls made while the app is in the background get cut off.
            while UIApplication.shared.applicationState != .active {
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            #endif
            if auth.isQRCodeExpired(token: qr.token) { status = "二维码已过期，请刷新"; return }
            let state: QishuiMusicAPI.QRStatus
            do {
                state = try await auth.pollQRCode(token: qr.token)
                failures = 0
            } catch let error as URLError {
                failures += 1
                if failures >= 5 { throw error }
                continue
            }
            try Task.checkCancellation()
            switch state {
            case .waiting: status = "等待使用汽水音乐扫码"
            case .scanned: status = "已扫码，请在汽水音乐中确认"
            case .processing: status = "正在等待平台完成登录，请稍候…"
            case .expired: status = "二维码已过期，请刷新"; return
            case .confirmed(let credentials):
                library.didLogin(credentials)
                ToastCenter.shared.show("汽水音乐已登录：\(credentials["nickname"] ?? "")")
                close()
                return
            }
        }
    }

    #if os(iOS)
    private func saveQR() {
        guard let image else { return }
        // Re-render with a white margin so the 汽水 scanner can read it from the album.
        let size = CGSize(width: image.size.width + 96, height: image.size.height + 96)
        let framed = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(x: 48, y: 48, width: image.size.width, height: image.size.height))
        }
        UIImageWriteToSavedPhotosAlbum(framed, nil, nil, nil)
        ToastCenter.shared.show("二维码已保存到相册")
    }
    #endif

    // MARK: Cookie

    private var cookieSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("粘贴汽水音乐网页版或 PC 客户端的 Cookie（至少包含 sessionid），或直接粘贴 sessionid 的值。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            TextEditor(text: $cookieText)
                .font(.system(size: 12, design: .monospaced))
                .frame(height: 120)
                .padding(8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            if let cookieMessage {
                Text(cookieMessage).font(.system(size: 12)).foregroundStyle(Theme.accent)
            }
            Button {
                loginWithCookie()
            } label: {
                HStack {
                    if cookieBusy { ProgressView().controlSize(.small) }
                    Text("验证并登录")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(cookieBusy || cookieText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Text("Cookie 等同于账号密码，只保存在本机。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 24)
    }

    private func loginWithCookie() {
        cookieBusy = true
        cookieMessage = nil
        let text = cookieText
        loginTask?.cancel()
        loginTask = Task { @MainActor in
            defer { cookieBusy = false }
            do {
                let account = try await QishuiMusicAPI.shared.loginWithCookie(text)
                library.didLogin(account)
                ToastCenter.shared.show("汽水音乐已登录：\(account["nickname"] ?? "")")
                close()
            } catch {
                cookieMessage = error.localizedDescription
            }
        }
    }

    private func close() {
        loginTask?.cancel()
        auth.cancelLogin()
        dismiss()
    }

    private static func qrImage(_ value: String) -> PlatformImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: .init(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cg, size: NSSize(width: 180, height: 180))
        #else
        return UIImage(cgImage: cg)
        #endif
    }
}

/// Hosts 汽水's own security-verification component (shown only when the
/// platform asks for it during the QR login).
private struct QishuiVerificationView: View {
    let webView: WKWebView
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text("汽水音乐安全验证").font(.headline)
            QishuiVerificationBrowser(webView: webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button("取消验证", action: onCancel).buttonStyle(.plain)
        }
        .padding()
    }
}

#if os(macOS)
private struct QishuiVerificationBrowser: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct QishuiVerificationBrowser: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
