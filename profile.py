"""KIDDS benchmark: 4-node (or multi-attacker) topology with an inline inspection appliance.

Topology:
  [client]      (10.10.1.1)   \
  [attacker(s)] (10.10.1.11+)  +---> [kidds] (10.10.1.2 / 10.10.2.1) ---> [server] (10.10.2.2)

Roles:
  - client:   generates legitimate traffic (wrk, wrk2, curl).
  - attacker: isolated DDoS/Slowloris attack generator(s).
  - kidds:    inline security middlebox running In-Kernel XDP and AF_XDP Zero-Copy daemons.
  - server:   protected target running high-performance Nginx.

All nodes boot Ubuntu 24.04, upgrade to the HWE kernel, and execute node-setup.sh.
Once setup finishes, /local/setup-state/done is created on all nodes.
"""

import geni.portal as portal
import geni.rspec.pg as pg
import geni.rspec.emulab as emulab  # noqa: F401

pc = portal.Context()

pc.defineParameter("kiddsType", "KIDDS Middlebox hardware type",
                   portal.ParameterType.NODETYPE, "",
                   longDescription="Hardware type for KIDDS intermediary appliance (e.g. m510, rs630, r6525, or leave empty for any available).")
pc.defineParameter("clientType", "Client / Generator hardware type",
                   portal.ParameterType.NODETYPE, "",
                   longDescription="Hardware type for benign load generator.")
pc.defineParameter("attackerType", "Attacker hardware type",
                   portal.ParameterType.NODETYPE, "",
                   longDescription="Hardware type for isolated attack generator(s) (leave empty for any available).")
pc.defineParameter("numAttackers", "Number of attacker nodes",
                   portal.ParameterType.INTEGER, 1,
                   longDescription="Number of isolated attacker nodes (default 1 => 4 nodes total).")
pc.defineParameter("serverType", "Server hardware type",
                   portal.ParameterType.NODETYPE, "",
                   longDescription="Hardware type for protected backend server.")
pc.defineParameter("topoMode", "Topology Link Mode",
                   portal.ParameterType.STRING, "lan",
                   legalValues=[("lan", "Shared LAN (Best-effort VLAN)"),
                                ("p2p", "Dual Point-to-Point Links (Bypasses LAN hub limitations)")],
                   longDescription="Choose 'p2p' if CloudLab fails to map shared_lan switch resources.")
pc.defineParameter("linkSpeed", "Link speed (Kbps)",
                   portal.ParameterType.INTEGER, 0,
                   longDescription="0 = auto/unconstrained best-effort line rate (10G/25G/100G). Use 0 to avoid mapper bandwidth rejections.")
pc.defineParameter("sameSwitch", "Keep all nodes on one switch",
                   portal.ParameterType.BOOLEAN, False,
                   longDescription="Minimizes latency and jitter. Uncheck if cluster lacks free nodes.")
pc.defineParameter("image", "Disk image",
                   portal.ParameterType.IMAGE,
                   "urn:publicid:IDN+emulab.net+image+emulab-ops//UBUNTU24-64-STD",
                   advanced=True)

params = pc.bindParameters()
request = pc.makeRequestRSpec()


def create_node(name, hw_type, role):
    node = request.RawPC(name)
    if hw_type and hw_type.strip():
        node.hardware_type = hw_type.strip()
    node.disk_image = params.image
    node.addService(pg.Execute(
        shell="bash",
        command="sudo nohup bash /local/repository/setup/node-setup.sh %s >/dev/null 2>&1 &" % role
    ))
    return node


# 1. Instantiate Nodes (client, attacker[s], kidds, server)
node_client = create_node("client", params.clientType, "client")
node_kidds  = create_node("kidds",  params.kiddsType,  "kidds")
node_server = create_node("server", params.serverType, "server")
attackers = []
for i in range(1, max(1, int(params.numAttackers)) + 1):
    aname = "attacker" if i == 1 else "attacker%d" % i
    # Reuse 'client' setup role so attacker gets Python, wrk, ethtool, and HWE kernel.
    attackers.append((aname, create_node(aname, params.attackerType, "client"), "10.10.1.%d" % (10 + i)))

if params.topoMode == "p2p":
    # Two independent LAN/Link segments (client/attackers <-> kidds, kidds <-> server):
    # Link 0: Client + Attackers <-> KIDDS (10.10.1.0/24)
    iface_client_out = node_client.addInterface("if0")
    iface_client_out.addAddress(pg.IPv4Address("10.10.1.1", "255.255.255.0"))

    iface_kidds_in = node_kidds.addInterface("if0")
    iface_kidds_in.addAddress(pg.IPv4Address("10.10.1.2", "255.255.255.0"))

    link0 = request.LAN("lan-client-kidds") if len(attackers) > 0 else request.Link("link-client-kidds")
    if params.linkSpeed > 0:
        link0.bandwidth = int(params.linkSpeed)
    link0.setNoBandwidthShaping()
    link0.addInterface(iface_client_out)
    link0.addInterface(iface_kidds_in)
    for _, anode, aip in attackers:
        aif = anode.addInterface("if0")
        aif.addAddress(pg.IPv4Address(aip, "255.255.255.0"))
        link0.addInterface(aif)

    # Link 1: KIDDS <-> Server (10.10.2.0/24)
    iface_kidds_out = node_kidds.addInterface("if1")
    iface_kidds_out.addAddress(pg.IPv4Address("10.10.2.1", "255.255.255.0"))

    iface_server_in = node_server.addInterface("if0")
    iface_server_in.addAddress(pg.IPv4Address("10.10.2.2", "255.255.255.0"))

    link1 = request.Link("link-kidds-server")
    if params.linkSpeed > 0:
        link1.bandwidth = int(params.linkSpeed)
    link1.setNoBandwidthShaping()
    link1.addInterface(iface_kidds_out)
    link1.addInterface(iface_server_in)

    if params.sameSwitch:
        link0.setNoInterSwitchLinks()
        link1.setNoInterSwitchLinks()
else:
    # Shared LAN mode with relaxed bandwidth (no 100G hard constraint that breaks 10G nodes)
    iface_client_out = node_client.addInterface("if0")
    iface_client_out.addAddress(pg.IPv4Address("10.10.1.1", "255.255.255.0"))

    iface_kidds = node_kidds.addInterface("if0")
    iface_kidds.addAddress(pg.IPv4Address("10.10.1.2", "255.255.255.0"))
    iface_kidds.addAddress(pg.IPv4Address("10.10.2.1", "255.255.255.0"))

    iface_server_in = node_server.addInterface("if0")
    iface_server_in.addAddress(pg.IPv4Address("10.10.2.2", "255.255.255.0"))

    lan = request.LAN("shared_lan")
    if params.linkSpeed > 0:
        lan.bandwidth = int(params.linkSpeed)
    lan.setNoBandwidthShaping()
    lan.addInterface(iface_client_out)
    for _, anode, aip in attackers:
        aif = anode.addInterface("if0")
        aif.addAddress(pg.IPv4Address(aip, "255.255.255.0"))
        lan.addInterface(aif)
    lan.addInterface(iface_kidds)
    lan.addInterface(iface_server_in)
    if params.sameSwitch:
        lan.setNoInterSwitchLinks()

pc.printRequestRSpec(request)
