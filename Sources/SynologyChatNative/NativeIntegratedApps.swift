import AppKit
import SwiftUI

/// Lists applications that the server connects to Chat. There is nothing to edit here, and an
/// unavailable list must not get in the way of managing webhooks, so failures stay quiet.
struct NativeIntegratedAppsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @State private var apps: [ChatIntegratedApp] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !apps.isEmpty {
                Text("App integrations").font(.nativeHeading).accessibilityAddTraits(.isHeader)
                Text("Applications integrated with Synology Chat").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(apps) { app in
                            HStack(spacing: 12) {
                                NativeIntegratedAppIcon(model: model, app: app)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: app.title).font(.nativeHeading)
                                    if let desc = app.desc {
                                        Text(verbatim: desc).font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityElement(children: .combine)
                        }
                    }
                }.frame(minHeight: CGFloat(min(apps.count, 2)) * 56, maxHeight: 130)
            }
        }
        .task(id: model.accountGeneration) {
            apps = []
            let loaded = await model.loadIntegratedApps()
            if !Task.isCancelled { apps = loaded }
        }
    }
}

private struct NativeIntegratedAppIcon: View {
    @ObservedObject var model: NativeChatPreviewModel
    let app: ChatIntegratedApp
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().interpolation(.high).scaledToFit() }
            else { Image(systemName: "app.badge").foregroundColor(NativeChatColors.muted) }
        }
        .frame(width: 32, height: 32).accessibilityHidden(true)
        .task(id: app.id) {
            guard let data = await model.integratedAppIcon(app), !Task.isCancelled else { return }
            image = NativeImagePreview.decode(data, maximumPixelSize: 96)
        }
    }
}
