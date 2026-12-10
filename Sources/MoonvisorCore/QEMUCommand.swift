import Foundation

/// Kurze Socket-Pfade für eine laufende VM. macOS erlaubt höchstens 104 Bytes pro Unix-Socket-Pfad,
/// deshalb liegen sie nicht im VM-Ordner, sondern unter dem kurzen Benutzer-Temp-Verzeichnis.
public struct RuntimeSockets: Codable, Hashable, Sendable {
    public var directory: String
    public var qmp: String { directory + "/qmp" }
    public var vnc: String { directory + "/vnc" }
    public var tpm: String { directory + "/tpm" }
    public var agent: String { directory + "/agent" }
    /// SPICE mit GL-Ausgabe (IOSurface) für den DirectX-Modus.
    public var spice: String { directory + "/spice" }

    public init(directory: String) {
        self.directory = directory
    }

    public static func make(for id: UUID) -> RuntimeSockets {
        var base = NSTemporaryDirectory()
        if base.utf8.count > 60 { base = "/tmp/" }
        if !base.hasSuffix("/") { base += "/" }
        let short = id.uuidString.prefix(8).lowercased()
        return RuntimeSockets(directory: base + "mv-" + short)
    }
}

public enum DisplayDevice: String, Sendable {
    /// Einfacher Framebuffer ohne Treiber. Nur mit einer Firmware, die ramfb selbst einrichtet (Homebrew-QEMU);
    /// die Firmware der Engine kennt ramfb nur als Teil von virtio-ramfb.
    case ramfb
    /// virtio-gpu, für Linux-Gäste mit dynamischer Auflösung.
    case virtioGPU
    /// virtio-gpu mit virglrenderer und Neptune (DirectX 11 über DXMT/Metal).
    case virtioGPUGL
    /// virtio-gpu mit eingebautem ramfb (Gerät aus UTMs QEMU, dort Standard): Firmware, Windows-Setup und Windows
    /// ohne Treiber zeigen über ramfb ein Bild, sobald der Treiber läuft, übernimmt virtio-gpu.
    case virtioRamfb
    /// virtio-ramfb mit virglrenderer und Neptune (DirectX).
    case virtioRamfbGL

    /// 3D über virglrenderer: Das Bild kommt dann per SPICE als IOSurface.
    public var usesGL: Bool { self == .virtioGPUGL || self == .virtioRamfbGL }
}

/// Baut die QEMU-Argumente für eine VM. Reine Funktion, damit sie testbar ist.
public struct QEMUCommand: Sendable {
    public var config: VMConfig
    public var bundle: VMBundle
    public var toolchain: Toolchain
    public var sockets: RuntimeSockets
    /// Zusätzliche CDs (z. B. Treiber-CD), die nach dem Installationsmedium angehängt werden.
    public var extraDiscs: [URL] = []
    /// Schnappschuss, der beim Start geladen wird (`-loadvm`).
    public var loadSnapshot: String?
    /// Bildwiederholrate des Mac-Bildschirms in Hz. Im DirectX-Modus meldet die virtuelle Grafikkarte sie an Windows.
    public var refreshRate: Int?

    public init(config: VMConfig, bundle: VMBundle, toolchain: Toolchain, sockets: RuntimeSockets, extraDiscs: [URL] = []) {
        self.config = config
        self.bundle = bundle
        self.toolchain = toolchain
        self.sockets = sockets
        self.extraDiscs = extraDiscs
    }

    /// Gerätesatz der Grafik: 1 = bis Moonvisor 0.2.16 (ramfb bzw. virtio-gpu-pci), 2 = virtio-ramfb mit der Engine.
    public static let currentDeviceRevision = 2

    /// Ein Schnappschuss mit Arbeitsspeicher lässt sich nur mit den Geräten laden, mit denen er entstand.
    /// Ältere Schnappschüsse kennen den Gerätesatz nicht und stammen aus Gerätesatz 1.
    public var deviceRevision: Int {
        loadSnapshot == nil ? Self.currentDeviceRevision : (config.deviceRevision ?? 1)
    }

    public var display: DisplayDevice {
        // Die UEFI-Firmware der Engine (aus UTM) richtet ein einzelnes ramfb nie ein, das Fenster zeigt dann nur
        // „Guest has not initialized the display“. Sie gibt ihr Bild über virtio-ramfb aus. Windows braucht das auch:
        // Mit reinem virtio-gpu bleibt das Bild bis zum Treiber leer („Display output is not active“), mit virtio-ramfb
        // zeigen Firmware, Setup und Windows ohne Treiber ein Bild, mit Treiber übernimmt virtio-gpu.
        let ramfbViaVirtio = deviceRevision >= 2 && toolchain.hasVirtioRamfb
        let windows = config.guestOS == .windows11
        switch config.graphics {
        case .basic: return ramfbViaVirtio ? .virtioRamfb : .ramfb
        case .virtio: return ramfbViaVirtio && windows ? .virtioRamfb : .virtioGPU
        case .directX:
            if toolchain.supportsDirectX { return ramfbViaVirtio && windows ? .virtioRamfbGL : .virtioGPUGL }
            return ramfbViaVirtio && windows ? .virtioRamfb : .virtioGPU
        case .automatic:
            guard windows else { return .virtioGPU }
            return ramfbViaVirtio ? .virtioRamfb : .ramfb
        }
    }

    /// QEMU trennt Optionen mit Kommas; Kommas in Werten werden verdoppelt.
    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: ",", with: ",,")
    }

    public var arguments: [String] {
        var a: [String] = []
        let e = Self.escape

        a += ["-name", e(config.name)]
        a += ["-nodefaults", "-no-user-config"]
        if let data = toolchain.dataDirectory {
            a += ["-L", data.path]
        }
        a += ["-machine", "virt,highmem=on"]
        // DirectX: Triton blendet Texturen in 4-KB-Schritten in den Gast ein; Hypervisor.framework arbeitet
        // sonst mit 16-KB-Seiten, verwirft diese Bereiche und QEMU bricht beim Zugriff ab (wie UTM).
        a += ["-accel", display.usesGL ? "hvf,ipa-granule-size=0x1000" : "hvf", "-cpu", "host"]
        a += ["-smp", "\(max(1, config.cpuCount))"]
        a += ["-m", "\(max(512, config.memoryMB))"]

        // Die Festplatte zuerst anlegen: savevm speichert den Arbeitsspeicher im ersten schnappschussfähigen Laufwerk.
        a += ["-drive", "if=none,id=hd0,format=qcow2,discard=unmap,detect-zeroes=unmap,file=\(e(bundle.diskURL.path))"]
        a += ["-drive", "if=pflash,format=raw,unit=0,readonly=on,file=\(e(toolchain.firmwareCode.path))"]
        a += ["-drive", "if=pflash,format=qcow2,unit=1,file=\(e(bundle.efiVarsURL.path))"]

        if config.tpmEnabled {
            a += ["-chardev", "socket,id=chrtpm,path=\(e(sockets.tpm))"]
            a += ["-tpmdev", "emulator,id=tpm0,chardev=chrtpm"]
            // PPI belegt eine Speicherregion, die Hypervisor.framework auf 16K-Seiten nicht abbilden kann.
            // Ältere QEMU-Versionen (z. B. die der Engine) haben gar kein PPI und kennen die Option nicht.
            a += ["-device", toolchain.tpmHasPPI ? "tpm-tis-device,tpmdev=tpm0,ppi=off" : "tpm-tis-device,tpmdev=tpm0"]
        }

        switch display {
        case .ramfb: a += ["-device", "ramfb"]
        case .virtioGPU: a += ["-device", "virtio-gpu-pci"]
        case .virtioRamfb: a += ["-device", "virtio-ramfb"]
        case .virtioGPUGL, .virtioRamfbGL:
            // Neptune transportiert Direct3D-Aufrufe des Triton-Treibers zum Mac; blob/hostmem für geteilte Texturen.
            let device = display == .virtioRamfbGL ? "virtio-ramfb-gl" : "virtio-gpu-gl-pci"
            var options = "\(device),hostmem=\(Self.gpuHostMemoryMB)M,blob=true,neptune=true"
            if let hz = guestRefreshRate { options += ",refresh_rate=\(hz * 1000)" }
            a += ["-device", options]
        }

        a += ["-device", "qemu-xhci,id=xhci"]
        a += ["-device", "usb-kbd,bus=xhci.0"]
        a += ["-device", "usb-tablet,bus=xhci.0"]

        var discs: [URL] = []
        if config.installMediaAttached, let iso = config.installMediaPath {
            discs.append(URL(fileURLWithPath: iso))
        }
        discs += extraDiscs
        for (index, disc) in discs.enumerated() {
            a += ["-drive", "if=none,id=cd\(index),media=cdrom,readonly=on,file=\(e(disc.path))"]
            a += ["-device", "usb-storage,bus=xhci.0,drive=cd\(index),removable=on,bootindex=\(index == 0 ? 1 : 10 + index)"]
        }

        if config.guestOS == .windows11 {
            // Windows on ARM bringt einen NVMe-Treiber mit, aber keinen virtio-blk-Treiber.
            a += ["-device", "nvme,drive=hd0,serial=moonvisor0,bootindex=0"]
        } else {
            a += ["-device", "virtio-blk-pci,drive=hd0,bootindex=0"]
        }

        switch config.networkMode {
        case .shared:
            var netdev = "user,id=net0"
            for fwd in config.portForwards {
                netdev += ",hostfwd=\(fwd.proto)::\(fwd.hostPort)-:\(fwd.guestPort)"
            }
            a += ["-netdev", netdev]
            a += ["-device", "virtio-net-pci,netdev=net0,mac=\(config.macAddress)"]
        case .vmnet, .bridged:
            // Eigene IP über den vmnet-Dienst (socket_vmnet); Portweiterleitungen sind dann unnötig.
            let socket = VMNet.service(for: config)?.socketPath ?? ""
            a += ["-netdev", "stream,id=net0,server=off,addr.type=unix,addr.path=\(e(socket))"]
            a += ["-device", "virtio-net-pci,netdev=net0,mac=\(config.macAddress)"]
        case .disconnected:
            break
        }

        if config.soundEnabled {
            a += ["-audiodev", "coreaudio,id=snd0,in.voices=0"]
            a += ["-device", "intel-hda", "-device", "hda-output,audiodev=snd0"]
        }

        // Kanal zu den Moonvisor Tools im Gast (Auflösung, Zwischenablage).
        a += ["-chardev", "socket,id=agent0,path=\(e(sockets.agent)),server=on,wait=off"]
        a += ["-device", "virtio-serial-pci,id=vser0"]
        a += ["-device", "virtserialport,bus=vser0.0,chardev=agent0,name=\(GuestTools.portName)"]

        a += ["-device", "virtio-balloon-pci"]
        a += ["-device", "virtio-rng-pci"]

        if config.guestOS == .windows11 {
            a += ["-rtc", "base=localtime"]
        }

        a += ["-display", "none"]
        if display.usesGL {
            // 3D-Bilder liefert QEMU nur über SPICE (IOSurface). VNC lehnt eine GL-Konsole ab und bricht den Start ab.
            // gl=es: OpenGL ES über ANGLE (Metal), wie UTM. Mit gl=on liefert die Engine kein Bild an den Client.
            a += ["-spice", "unix=on,addr=\(e(sockets.spice)),disable-ticketing=on,gl=es,image-compression=off,playback-compression=off,streaming-video=off"]
        } else {
            a += ["-vnc", "unix:\(e(sockets.vnc))"]
        }
        a += ["-qmp", "unix:\(e(sockets.qmp)),server=on,wait=off"]
        if let loadSnapshot {
            a += ["-loadvm", loadSnapshot]
        }
        return a
    }

    /// Bildwiederholrate für Windows in Hz, falls die Engine sie weitergeben kann (Angabe an QEMU in mHz).
    /// Ohne sie meldet QEMU 75 Hz. Auf einem 60-Hz-Bildschirm fällt dann jedes fünfte Bild aus dem Takt des Macs:
    /// Spiele ruckeln, auch wenn sie genug Bilder schaffen.
    public var guestRefreshRate: Int? {
        guard display.usesGL, toolchain.gpuHasRefreshRate, let refreshRate, (24...240).contains(refreshRate) else { return nil }
        return refreshRate
    }

    /// Laufwerk des Installationsmediums: Es wird als erste CD angelegt.
    public static let installMediaDrive = "cd0"

    /// Gemeinsamer Grafikspeicher für Neptune (Texturen zwischen Gast und Metal).
    /// Wie UTM: Triton legt Texturen und Puffer in diesem Bereich ab.
    static let gpuHostMemoryMB = 8192

    /// Umgebung für den QEMU-Prozess. Mit DirectX braucht virglrenderer ANGLE (Metal), den Render-Server und DXMT.
    public var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        guard display.usesGL, let engine = toolchain.enginePrefix else { return env }
        let frameworks = engine.appendingPathComponent("Frameworks")
        let dxmt = frameworks.appendingPathComponent("dxmt-native.framework/Versions/A/dxmt-native").path
        env["ANGLE_DEFAULT_PLATFORM"] = "metal"
        env["RENDER_SERVER_EXEC_PATH"] = engine.appendingPathComponent("libexec/virgl_render_server").path
        env["NPT_BACKEND"] = "dxmt"
        env["NPT_D3D11_LIBRARY_PATH"] = dxmt
        env["NPT_D3D12_LIBRARY_PATH"] = dxmt
        env["NPT_DXGI_LIBRARY_PATH"] = dxmt
        env["DYLD_FALLBACK_FRAMEWORK_PATH"] = frameworks.path
        // virglrenderer legt hier den geteilten Speicher für Triton an (wie UTM). Ohne ihn bricht QEMU ab,
        // sobald Windows den DirectX-Treiber benutzt.
        env["XDG_RUNTIME_DIR"] = sockets.directory
        return env
    }

    public var swtpmArguments: [String] {
        [
            "socket", "--tpm2",
            "--tpmstate", "dir=\(bundle.tpmStateURL.path)",
            "--ctrl", "type=unixio,path=\(sockets.tpm)",
            "--terminate",
        ]
    }
}
