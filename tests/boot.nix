# Minimal boot proof for the FreeSWITCH stack: the smallest telephony
# node that still exercises kernel -> systemd -> freeswitch -> sofia.
#
# Built for KVM-less runners (GitHub arm64 hosts expose no /dev/kvm):
# kvm = false drops the derivation's kvm system-feature requirement so
# the suite runs under same-arch TCG, and the guest is slimmed (no
# sounds package, webphone, TURN or recordings) so it reaches the test
# driver's fixed 300s serial-shell connect window despite TCG slowness.
{
  telephonyModule,
  webphonePackage,
  kvm ? true,
  slowBoot ? false,
}:
let
  common = import ./common.nix { inherit telephonyModule webphonePackage; };

  # wait_for_freeswitch takes plain seconds (it builds the timedeltas).
  bootTimeouts = if slowBoot then ", port_timeout=900, unit_timeout=600" else "";
in
{
  name = if kvm then "telephony-boot" else "telephony-boot-tcg";

  requiredFeatures.kvm = kvm;

  nodes.machine =
    { ... }:
    {
      imports = common.baseNode;

      services.telephony = {
        # Keep the guest minimal: every dropped component shrinks the
        # closure and the boot-time store registration (TCG is slow).
        sounds.package = null;
        recording.enable = false;
        webphone.enable = false;
        turn.enable = false;
        # The ops tooling closure (~tens of MB) is asserted in the pbx
        # suite; the TCG boot proof does not need it aboard.
        opsTools.enable = false;
      };

      # MTTCG: more guest vCPUs -> more host threads under TCG.
      virtualisation.cores = 4;
    };

  testScript = ''
    ${common.bootWait}

    wait_for_freeswitch(machine, "test-es-4d5e6f"${bootTimeouts})

    # sofia bound its SIP listeners on a real interface: a listener
    # must exist AND it must not be the silent loopback fallback (no
    # default route => 127.0.0.1, every external SIP feature dead).
    for proto in ("-ltn", "-lun"):
        listeners = machine.succeed(f"ss -H {proto} 'sport = :5060'")
        assert listeners.strip(), f"no 5060 listener ({proto})"
        assert "127.0.0.1:5060" not in listeners, f"loopback fallback ({proto}):\n{listeners}"

    # Both generated profiles came up and answer fs_cli.
    status = machine.succeed("fs_cli -p test-es-4d5e6f -x 'sofia status'")
    assert "internal" in status and "external" in status, status

    # The loopback secure-WebSocket transport (for the nginx wss proxy) is
    # bound: sofia's wss listener on 7443.
    machine.succeed("ss -ltn 'sport = :7443' | grep -q ':7443'")
  '';
}
