import Foundation
import AppKit

// Checks the repo's latest GitHub release. If it is a newer build, one click downloads it,
// swaps it in place of this app and relaunches. Needs the repo to be public.
final class Updater: ObservableObject {
    @Published var available: Int? = nil
    @Published var status = ""
    @Published var busy = false
    let current = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
    var versionText: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
    private var url: URL?
    private let api = URL(string: "https://api.github.com/repos/yurrjacob/djken_software/releases/latest")!
    private var timer: Timer?

    func startChecking() {
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.check() }
    }

    func check() {
        var req = URLRequest(url: api); req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var found: (Int, URL)? = nil
            if code == 200, let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = j["tag_name"] as? String, let n = Int(tag.replacingOccurrences(of: "build-", with: "")),
               let assets = j["assets"] as? [[String: Any]],
               let a = assets.first(where: { ($0["name"] as? String) == "ROLLBOX.zip" }), let s = a["browser_download_url"] as? String, let u = URL(string: s) {
                found = (n, u)
            }
            DispatchQueue.main.async {
                if let (n, u) = found {
                    self.url = u; self.available = n > self.current ? n : nil
                    self.status = n > self.current ? "Version 1.\(n) is ready" : "You're up to date"
                } else {
                    self.status = err != nil ? "Can't reach GitHub (offline?)" : code == 404 ? "Updates need the GitHub repo to be public" : "Couldn't check for updates"
                }
            }
        }.resume()
    }

    func install() {
        guard let url, !busy else { return }
        busy = true; status = "Downloading the update"
        URLSession.shared.downloadTask(with: url) { file, _, err in
            let fail = { (msg: String) in DispatchQueue.main.async { self.busy = false; self.status = msg } }
            guard let file, err == nil else { return fail("Download failed, try again") }
            let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent("rollbox-update-\(UUID().uuidString)")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let unzip = Process(); unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto"); unzip.arguments = ["-x", "-k", file.path, dir.path]
            try? unzip.run(); unzip.waitUntilExit()
            let newApp = dir.appendingPathComponent("ROLLBOX.app"), dest = Bundle.main.bundleURL
            guard fm.fileExists(atPath: newApp.appendingPathComponent("Contents/MacOS/ROLLBOX").path) else { return fail("The update was damaged, try again") }
            do { _ = try fm.replaceItemAt(dest, withItemAt: newApp) } catch { return fail("Couldn't replace the app: \(error.localizedDescription)") }
            DispatchQueue.main.async {
                let relaunch = Process(); relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
                relaunch.arguments = ["-c", "sleep 1; open \"\(dest.path)\""]
                try? relaunch.run()
                NSApp.terminate(nil)
            }
        }.resume()
    }
}
