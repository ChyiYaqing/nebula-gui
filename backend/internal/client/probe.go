package client

import (
	"encoding/binary"
	"net/netip"
)

// validateProbeTarget returns the node's address and this device's own address in the
// certificate network containing it, which is the only address a probe may leave from.
func validateProbeTarget(text string, networks []string) (target, local netip.Addr, err error) {
	address, err := netip.ParseAddr(text)
	if err != nil || address.Zone() != "" {
		return netip.Addr{}, netip.Addr{}, problem("invalid_target", "请输入 Nebula 节点的 IP 地址。", "address")
	}
	address = address.Unmap()
	if !address.IsGlobalUnicast() {
		return netip.Addr{}, netip.Addr{}, problem("invalid_target", "只能测试 Nebula 网段内的单播地址。", "address")
	}
	for _, text := range networks {
		prefix, err := netip.ParsePrefix(text)
		if err != nil {
			continue
		}
		if prefix.Addr().Unmap() == address {
			return netip.Addr{}, netip.Addr{}, problem("invalid_target", "请输入其他节点的地址。", "address")
		}
		if prefix.Contains(address) {
			if address.Is4() && prefix.Bits() < 31 {
				octets := address.As4()
				host := binary.BigEndian.Uint32(octets[:]) & (^uint32(0) >> uint(prefix.Bits()))
				if host == 0 || host == (^uint32(0)>>uint(prefix.Bits())) {
					return netip.Addr{}, netip.Addr{}, problem("invalid_target", "不能测试网段地址或广播地址。", "address")
				}
			}
			if !local.IsValid() {
				local = prefix.Addr().Unmap()
			}
		}
	}
	if !local.IsValid() {
		return netip.Addr{}, netip.Addr{}, problem("invalid_target", "目标不在当前网络证书声明的 Nebula 网段内。", "address")
	}
	return address, local, nil
}
