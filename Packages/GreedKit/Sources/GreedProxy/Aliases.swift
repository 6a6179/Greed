import GreedProtocol

// Network.framework declares IPv4Address, IPv6Address and IPAddress too. Inside this module the wire-level types win;
// the Network ones are spelled out where they are needed. Public signatures name the module explicitly because a
// public alias would collide in clients that import both.
typealias IPv4Address = GreedProtocol.IPv4Address
typealias IPv6Address = GreedProtocol.IPv6Address
typealias IPAddress = GreedProtocol.IPAddress
