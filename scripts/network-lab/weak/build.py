import argparse
import os
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

LAB = Path(__file__).resolve().parent
ROOT = LAB.parents[2]
NETWORK = ROOT / "Pixiv-SwiftUI/Core/Network"


def source(name):
    return (NETWORK / (name + ".swift")).read_text()


def once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"Network source changed; review lab adapter for {old!r}")
    return text.replace(old, new)


def between(text, start, stop):
    first = text.index(start)
    return text[first : text.index(stop, first)]


def build(tmp, *, live=False):
    native = ROOT / "NativeCurl"
    core = (
        Path(os.getenv("NATIVE_CURL_XCFRAMEWORK", native / "Artifacts/NativeCurlCore.xcframework"))
        / "macos-arm64_x86_64"
    )
    if not (core / "libNativeCurlCore.a").is_file():
        raise FileNotFoundError("Set NATIVE_CURL_XCFRAMEWORK to the extracted NativeCurlCore.xcframework")
    bridge = native / "Sources/NativeCurl"
    includes = ["-I", str(core / "Headers"), "-I", str(bridge / "include")]
    (tmp / "module.modulemap").write_text(
        f'module NativeCurl {{ header "{bridge}/include/NativeCurl.h" export * }}'
    )
    subprocess.run(
        ["xcrun", "clang", "-O2", *includes, "-c", bridge / "NativeCurl.c", "-o", tmp / "bridge.o"],
        check=True,
    )

    # Assemble a direct-API-only CLI from the production send/run methods. Exclude
    # UI state, proxy setup, NWPathMonitor and the two unrelated URLSession paths.
    coord = source("PixivTransferCoordinator")
    coord = (
        coord[: coord.index("    private var system =")]
        + "    private var active: [UUID: ActiveTransfer] = [:]\n    let generation: UInt64 = 0\n"
        + coord[coord.index("    func send(") :]
    )
    coord = once(coord, "NetworkModeStore.shared.useDirectConnection", "true")
    coord = once(coord, "NetworkModeStore.shared.currentMode == .ech", 'Lab.policy == "live-ech"')
    coord = once(
        coord,
        between(coord, "        case .system:", "        case .direct:"),
        "        case .system, .officialImages: throw PixivDirectConnectionError.unsupportedHost\n",
    )
    transport = source("PixivTransport")
    transport = (
        transport[: transport.index("struct PixivURLSessionTransport")]
        + transport[transport.index("struct PixivNativeDirectTransport") :]
    )
    config = source("PixivNetworkConfiguration")
    config = once(
        config,
        between(config, "    nonisolated static var isDirectMode", "    nonisolated static func isPixivHost"),
        "",
    )
    attempts = source("PixivDirectAttempts")
    if not live:
        config = once(config, 'domain: "pixiv.net"', 'domain: "lab.test"')
        attempts = once(attempts, '"app-api.pixiv.net"', '"api.lab.test"')
    errors = between(source("Client/NetworkClient"), "enum NetworkError:", "enum APIEndpoint")
    (tmp / "App.swift").write_text(f"{coord}\n{transport}\n{config}\n{errors}\n{attempts}")

    direct = source("PixivDirectConnection")
    if not live:
        direct = loopback(direct)
    return compile_probe(tmp, core, includes, direct)


def loopback(direct):
    direct = once(
        direct,
        "await PixivDirectDNSResolver.shared.addresses(for: host, fallbackAddresses: fallbackAddresses, deadline: deadline)",
        '["A", "B"]',
    )
    direct = once(
        direct,
        "addresses = attempts?.candidates(ordered) ?? ordered",
        "addresses = Lab.order(attempts?.candidates(ordered) ?? ordered)",
    )
    direct = once(
        direct,
        "let firstResponseDeadline = DispatchTime.now() + min(deadline.remainingTimeInterval, 10)",
        "let firstResponseDeadline = DispatchTime.now() + min(deadline.remainingTimeInterval, Lab.headerSeconds)",
    )
    direct = once(
        direct,
        "let transfer = PixivCurlTransfer(request: request, deadline: deadline, firstResponseDeadline: firstResponseDeadline,",
        "let transfer = PixivCurlTransfer(request: request, deadline: deadline, firstResponseDeadline: "
        "Lab.perAddress ? DispatchTime.now() + min(deadline.remainingTimeInterval, Lab.headerSeconds) : firstResponseDeadline,",
    )
    direct = once(
        direct,
        "guard DispatchTime.now() < firstResponseDeadline else",
        "guard Lab.perAddress || DispatchTime.now() < firstResponseDeadline else",
    )
    direct = once(
        direct,
        "let fresh = attempts?.begin(address) == true || !pixivCanReplay(request)",
        "Lab.record(address)\n            let retry = attempts?.begin(address) == true || !pixivCanReplay(request)\n"
        '            let fresh = ["reuse", "fresh", "switch", "both"].contains(Lab.policy) ? Lab.fresh : retry',
    )
    direct = once(direct, "try await self.multi.perform", "try await Lab.pool(self.multi, host: host).perform")
    direct = once(
        direct, "long(CURLOPT_PIPEWAIT, 1)", 'long(CURLOPT_PIPEWAIT, Lab.policy == "no-pipewait" ? 0 : 1)'
    )
    direct = once(
        direct,
        between(direct, "        let target = address.contains", "        guard let connectTo"),
        """
        guard url.host == "api.lab.test" || url.host == "image.lab.test" else { throw PixivDirectConnectionError.unsupportedHost }
        try string(CURLOPT_CAINFO, Lab.ca)
        transfer.connectTo = curl_slist_append(nil, "::127.0.0.1:\\(Lab.port(address))")
""",
    )
    return direct


def compile_probe(tmp, core, includes, direct):
    (tmp / "Direct.swift").write_text(direct)
    multi = once(
        source("PixivCurlMulti"),
        "(CURLMOPT_MAX_HOST_CONNECTIONS, 6)",
        '(CURLMOPT_MAX_HOST_CONNECTIONS, Lab.policy == "limit-one" ? 1 : 6)',
    )
    (tmp / "Multi.swift").write_text(multi)
    sources = [
        "PixivDirectConnectionError",
        "PixivDirectDNSResolver",
        "PixivDirectDNSMessage",
        "PixivECHResolver",
        "PixivTransferAttempt",
        "../Utils/Logging/AppLogMessage",
        "../../Shared/Extensions/String+Privacy",
        "PixivTransferBody",
        "PixivTransferRoute",
        "PixivImageDomain",
        "Client/PixivFileTransfer",
        "Client/PixivDownloadStreamSupport",
    ]
    exe = tmp / "probe"
    subprocess.run(
        [
            "xcrun",
            "swiftc",
            "-swift-version",
            "6",
            "-O",
            "-I",
            tmp,
            *includes,
            *(NETWORK / (name + ".swift") for name in sources),
            tmp / "App.swift",
            tmp / "Direct.swift",
            LAB / "Probe.swift",
            tmp / "Multi.swift",
            tmp / "bridge.o",
            core / "libNativeCurlCore.a",
            "-lz",
            "-licucore",
            "-liconv",
            "-framework",
            "Security",
            "-framework",
            "SystemConfiguration",
            "-framework",
            "CoreFoundation",
            "-o",
            exe,
        ],
        check=True,
    )
    return exe


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Verify real public API and image paths via Swift transport")
    parser.add_argument("--live", action="store_true", required=True)
    parser.parse_args()
    with TemporaryDirectory(prefix="pixiv-live-") as folder:
        probe = build(Path(folder), live=True)
        for mode in ("live-ech", "live-h3"):
            subprocess.run([probe, "-pixivImageDomain", "http3-origin", "live", "public", mode], check=True)
