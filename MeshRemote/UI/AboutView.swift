import SwiftUI

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showGuide = false

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }

    /// The app icon, pulled from the compiled bundle so it always matches
    /// whatever icon the app actually shipped with.
    private var appIcon: UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last else { return nil }
        return UIImage(named: name)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 10) {
                        if let appIcon {
                            Image(uiImage: appIcon)
                                .resizable()
                                .frame(width: 84, height: 84)
                                .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                                .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
                        } else {
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.system(size: 40))
                                .foregroundStyle(Color.accentColor)
                        }
                        Text("MeshRemote")
                            .font(.title2.weight(.semibold))
                        Text("Version \(version)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .listRowBackground(Color.clear)
                }

                Section("About MeshRemote") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("MeshRemote is the official MeshCentral app for iPhone and iPad. Micah Ross maintains the app as part of the MeshCentral project.")
                        Text("Use MeshRemote to check device status, open remote desktop and terminal sessions, transfer files, and send power commands. To manage users, permissions, device groups, or server settings, use the MeshCentral web interface.")
                    }
                    .font(.callout)
                }

                Section {
                    Button {
                        showGuide = true
                    } label: {
                        Label("Setup Guide", systemImage: "book")
                    }
                    if let issues = URL(string: "https://github.com/MeshCentral-org/MeshRemote/issues") {
                        Link(destination: issues) {
                            Label("Report a Bug or Issue", systemImage: "ladybug")
                        }
                    }
                } footer: {
                    Text("GitHub issues are public. Remove passwords, tokens, and private server details before posting.")
                }

                Section("Acknowledgements") {
                    DisclosureGroup("MeshRemote — Apache License 2.0") {
                        ForEach(["NOTICE", "LICENSE"], id: \.self) { name in
                            if let url = Bundle.main.url(forResource: name, withExtension: nil),
                               let text = try? String(contentsOf: url, encoding: .utf8) {
                                Text(verbatim: text)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .font(.callout)

                    DisclosureGroup("MeshCentral") {
                        Text("MeshCentral was created by Ylian Saint-Hilaire. MeshCentral is © Intel Corporation and licensed under the Apache License, Version 2.0. MeshRemote communicates with MeshCentral servers through their published interfaces.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)

                    DisclosureGroup("SwiftTerm") {
                        Text(Self.swiftTermLicense)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)

                    DisclosureGroup("Trademarks") {
                        Text(Self.trademarkNotice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }

                Section {
                    if let url = URL(string: "https://paypal.me/HolyHoboDev") {
                        Link(destination: url) {
                            Label("Support the Maintainer", systemImage: "heart")
                        }
                    }
                } footer: {
                    Text("MeshRemote is free. Optional contributions through this link go directly to Micah Ross, the app’s maintainer.")
                }
            }
            .listStyle(.insetGrouped)
            .fullScreenCover(isPresented: $showGuide) {
                OnboardingView { }
            }
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

extension AboutView {
    /// SwiftTerm's MIT license — shipped verbatim as required for distribution.
    static let swiftTermLicense = """
    Copyright (c) 2019-2022 Miguel de Icaza (https://github.com/migueldeicaza)
    Copyright (c) 2017-2019, The xterm.js authors (https://github.com/xtermjs/xterm.js)
    Copyright (c) 2014-2016, SourceLair Private Company (https://www.sourcelair.com)
    Copyright (c) 2012-2013, Christopher Jeffrey (https://github.com/chjj/)

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
    """

    /// Trademark notice for the platform logos used as device-type icons.
    static let trademarkNotice = """
    Device-type icons depict third-party logos used only to identify the operating system of a device. MeshRemote is not affiliated with, endorsed by, or sponsored by these companies.

    Apple and the Apple logo are trademarks of Apple Inc., registered in the U.S. and other countries.

    Microsoft, Windows, and the Windows logo are trademarks of the Microsoft group of companies.

    Linux® is the registered trademark of Linus Torvalds in the U.S. and other countries. The Tux penguin logo was created by Larry Ewing.

    All other trademarks are the property of their respective owners.
    """
}
