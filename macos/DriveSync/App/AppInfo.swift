import Foundation

/// Product identity and attribution strings, kept in one place so the About panel, Settings and
/// onboarding say the same thing: DriveSync and dsync, the command-line tool it is built on, are
/// both open-source projects by ScaleNinja (MIT).
enum AppInfo {
    static let name = "DriveSync"
    static let publisher = "ScaleNinja Software LLP"
    static let copyright = "© 2026 ScaleNinja Software LLP"
    static let productPage = URL(string: "https://scaleninja.com/drivesync/")!
    static let dsyncSource = URL(string: "https://github.com/scaleninja/drivesync")!
    static let dsyncSetupGuide = URL(string: "https://github.com/scaleninja/drivesync#setup")!
    /// The licence DriveSync and dsync share (MIT).
    static let licenseAgreement = URL(string: "https://github.com/scaleninja/drivesync/blob/main/LICENSE")!

    static let tagline = "Keeps local folders in sync with Google Drive."
    static let builtOn = "Built on dsync, ScaleNinja's open-source command-line tool (MIT License): a small, fast utility that keeps a local folder and a Google Drive folder in sync."

    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// dsync's license, reproduced as its terms require for the copy bundled with the app.
    static let dsyncLicense = """
    MIT License

    Copyright (c) 2026 ScaleNinja

    Permission is hereby granted, free of charge, to any person obtaining a copy \
    of this software and associated documentation files (the "Software"), to deal \
    in the Software without restriction, including without limitation the rights \
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell \
    copies of the Software, and to permit persons to whom the Software is \
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all \
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR \
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, \
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE \
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER \
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, \
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE \
    SOFTWARE.
    """
}
