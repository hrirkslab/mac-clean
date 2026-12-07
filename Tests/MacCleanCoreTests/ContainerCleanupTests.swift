import Testing
@testable import MacCleanCore

struct ContainerCleanupTests {
    @Test func onlyAcceptsExplicitLoopbackPodmanMachineSockets() {
        #expect(ContainerCleanup.isLocalPodmanEndpoint("ssh://core@127.0.0.1:61072/run/user/501/podman/podman.sock"))
        #expect(ContainerCleanup.isLocalPodmanEndpoint("ssh://root@127.0.0.1:61072/run/podman/podman.sock"))
        for endpoint in [
            "ssh://core@192.0.2.1:61072/run/user/501/podman/podman.sock",
            "ssh://core@localhost:61072/run/user/501/podman/podman.sock",
            "ssh://root@127.0.0.1:61072/run/user/../podman/podman.sock",
            "ssh://user@127.0.0.1:61072/run/podman/podman.sock",
            "ssh://root@127.0.0.1:61072/run/podman/podman.sock?remote=yes"
        ] {
            #expect(!ContainerCleanup.isLocalPodmanEndpoint(endpoint))
        }
    }
}
