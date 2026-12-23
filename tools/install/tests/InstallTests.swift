// SPDX-License-Identifier: BSD-3-Clause

import AppInstall
import Testing

@Suite struct InstallTests {
  @Test func names() {
    #expect(Install.validName("hello"))
    #expect(Install.validName("my-app_2.x"))
    #expect(!Install.validName(""))
    #expect(!Install.validName(".hidden"))
    #expect(!Install.validName(".."))
    #expect(!Install.validName("a/b"))
    #expect(!Install.validName("a b"))
    #expect(!Install.validName("a;b"))
    #expect(!Install.validName(String(repeating: "a", count: 65)))
  }

  @Test func arguments() {
    #expect(Install.validArgument("--fast"))
    #expect(Install.validArgument("one"))
    #expect(!Install.validArgument("two words"))
    #expect(!Install.validArgument(""))
    #expect(!Install.validArgument("it's"))
    #expect(!Install.validArgument("a\nb"))
  }

  @Test func manifests() {
    let ok = "# an app\nservice notes\nprogram notes\napp Notes\nmount /data fs/volume create\n"
    #expect(Install.manifestProblem(ok, name: "notes", program: "notes") == nil)
    #expect(Install.manifestProblem(ok, name: "other", program: "notes") == "its `service` is `notes`, not `other`")
    #expect(Install.manifestProblem(ok, name: "notes", program: "x") == "its `program` is `notes`, not `x`")
    #expect(Install.manifestProblem("service notes\nprogram notes\n", name: "notes", program: "notes")
              == "it has no `app` line")
    #expect(Install.manifestProblem("", name: "notes", program: "notes") == "its `service` is missing, not `notes`")
    // A commented-out app line isn't one.
    #expect(Install.manifestProblem("service n\nprogram n\n# app N\n", name: "n", program: "n") == "it has no `app` line")
    #expect(Install.manifestProblem(Install.defaultManifest(name: "n", program: "p"), name: "n", program: "p") == nil)
  }

  @Test func anIconTheManifestNames() {
    let m = "service n\nprogram p\napp N\nicon n.icon # its own\n"
    #expect(Install.iconFile(m) == "n.icon" && Install.iconFile("service n\n# icon x\n") == nil)
    #expect(Install.manifestProblem(m, name: "n", program: "p") == nil)
    for bad in ["../x.icon", ".hidden", "p", "manifest", "bin"] {
      #expect(Install.manifestProblem("service n\nprogram p\napp N\nicon \(bad)\n", name: "n", program: "p")
                == "its `icon` file `\(bad)` isn't a plain file name for the app's directory", "\(bad)")
    }
    // The launcher's list goes on with the icon's path for an app that has one.
    #expect(Install.parseApps("n\tN\tstopped\tapp\t\t/data/apps/n/n.icon\n").count == 1)
  }

  @Test func appsAndStatus() {
    let apps = Install.parseApps("va\tVolume Test App\trunning\tapp\nb\tB\tstopped\tpreferences\nbad line\n")
    #expect(apps.count == 2)
    #expect(apps[0] == Install.AppLine(service: "va", name: "Volume Test App", running: true, kind: "app"))
    #expect(!apps[1].running)

    let text = "fs running restarts 0\nva stopped restarts 0 volume\nvb not started restarts 0\nvc exited 3 restarts 1 volume\n"
    #expect(Install.status(of: "va", in: text)?.state == "stopped")
    #expect(Install.status(of: "va", in: text)?.volume == true)
    #expect(Install.status(of: "vb", in: text)?.state == "not started")
    #expect(Install.status(of: "vb", in: text)?.volume == false)
    #expect(Install.status(of: "vc", in: text)?.state == "exited 3")
    #expect(Install.status(of: "vc", in: text)?.restarts == 1)
    #expect(Install.status(of: "fs", in: text)?.live == true)
    #expect(Install.status(of: "v", in: text) == nil)
    #expect(Install.status(of: "va", in: "va running restarts 2 volume\r\n")?.line == "va running restarts 2 volume")
  }

  /// An app the loader refused for the libraries it was linked against (D202) says so in `status`,
  /// and `apps` marks it `rebuild`: not running, and not a state the loop mistakes for stopped.
  @Test func anAppThatNeedsARebuild() {
    let text = "fs running restarts 0\nold rebuild needed: built for another system restarts 0 volume\nok stopped restarts 0 volume\n"
    let old = Install.status(of: "old", in: text)
    #expect(old?.state == "rebuild needed: built for another system")
    #expect(old?.volume == true && old?.live == false && old?.restarts == 0)
    #expect(old.map(Install.needsRebuild) == true)
    #expect(Install.status(of: "ok", in: text).map(Install.needsRebuild) == false)
    #expect(Install.status(of: "fs", in: text).map(Install.needsRebuild) == false)
    let apps = Install.parseApps("old\tOld\trebuild\tapp\nok\tOk\tstopped\tapp\n")
    #expect(apps.count == 2 && !apps[0].running && !apps[1].running)
  }

  @Test func commands() {
    #expect(Install.putCommand(name: "n", program: "p", manifest: true)
              == "mkdir -p /data/apps/n/bin && cp /mnt/term/root/p /data/apps/n/bin/p"
              + " && cp /mnt/term/root/manifest /data/apps/n/manifest && attr /data/apps/n/bin/p Program:Executable true")
    #expect(!Install.putCommand(name: "n", program: "p", manifest: false).contains("manifest"))
    // An icon the manifest names goes in the app's directory.
    #expect(Install.putCommand(name: "n", program: "p", manifest: true, icon: "n.icon")
              == "mkdir -p /data/apps/n/bin && cp /mnt/term/root/p /data/apps/n/bin/p"
              + " && cp /mnt/term/root/manifest /data/apps/n/manifest && cp /mnt/term/root/n.icon /data/apps/n/n.icon"
              + " && attr /data/apps/n/bin/p Program:Executable true")
    #expect(Install.ctl("start n a b") == "echo start n a b >/svc/launcher/ctl")
  }

  @Test func reloadCommands() {
    #expect(Install.reloadCommand(name: "f.so", to: "/data/hot/f.so")
              == "cp /mnt/term/root/f.so /data/hot/f.so.new && mv /data/hot/f.so.new /data/hot/f.so")
    #expect(Install.reloadCommand(name: "f.so", to: "/data/apps/a/hot/f.so")
              == "mkdir -p /data/apps/a/hot && cp /mnt/term/root/f.so /data/apps/a/hot/f.so.new"
              + " && attr /data/apps/a/hot/f.so.new Program:Executable true"
              + " && mv /data/apps/a/hot/f.so.new /data/apps/a/hot/f.so")
  }

  @Test func log() {
    let log = "[    3.100] 1:2> early\r\n[   12.250] 5:6> hello 1\n[   12.251] 5:6> hello 2\nnot a record\n"
    #expect(Install.lastTime(log) == 12251)
    #expect(Install.lastTime("") == -1)
    #expect(Install.lines(after: 12250, in: log) == ["[   12.251] 5:6> hello 2"])
    #expect(Install.lines(after: -1, in: log).count == 3)
    #expect(Install.lines(after: 20000, in: log).isEmpty)
    // A WARNING or ERROR record has a letter after its tid (D209); it is a record like the others.
    #expect(Install.lines(after: 0, in: "[    1.000] 5:6 W> a warning\n[    1.001] 5:6 E> an error\n").count == 2)
    // The sessions that read the log are not part of it.
    #expect(Install.lines(after: 0, in: "[    1.000] 5:6> cpu: session from 10.0.2.2!55514\n[    1.001] 5:6> cpu: session from 10.0.2.2!55514 ended\n[    1.002] 7:8> app\n") == ["[    1.002] 7:8> app"])
  }
}
