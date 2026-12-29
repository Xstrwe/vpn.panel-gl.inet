// usage: ucode gen.uc <linkfile> <server_ip> <mode ru|all>  -> prints a vless config
//        ucode gen.uc --base <mode ru|all>                  -> inbounds, routing, placeholder proxy
import * as fs from 'fs';
function die(m) { warn(m + "\n"); exit(1); }
function dec(s) {
	s = replace(s, /\+/g, ' ');
	return replace(s, /%([0-9A-Fa-f]{2})/g, (m, h) => chr(hex(h)));
}
function is_ipv4(s) {
	return match(s, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) != null;
}
function is_ipv6(s) {
	return index(s, ':') >= 0;
}
function split_host_port(addr, defport) {
	addr = trim(addr || '');
	if (addr == '') return [ '127.0.0.1', defport ];
	if (substr(addr, 0, 1) == '[') {
		let end = index(addr, ']');
		if (end > 0) {
			let host = substr(addr, 1, end - 1);
			let rest = substr(addr, end + 1);
			let port = defport;
			if (substr(rest, 0, 1) == ':' && rest != ':') port = +substr(rest, 1);
			return [ host, port ];
		}
	}
	let colon = rindex(addr, ':');
	if (colon > 0 && index(addr, ':') == colon) {
		return [ substr(addr, 0, colon), +substr(addr, colon + 1) ];
	}
	return [ addr, defport ];
}
function conf_tunnel_port() {
	let envp = getenv('CARDINAL_TUNNEL_PORT') || '';
	if (envp != '' && +envp > 0) return +envp;
	let conf = getenv('VPS_SYNC_CONF') || '/etc/panel/vps-sync.conf';
	let text = fs.readfile(conf) || '';
	for (let line in split(text, '\n')) {
		line = trim(line);
		if (index(line, 'CARDINAL_TUNNEL_PORT=') != 0) continue;
		let v = trim(substr(line, length('CARDINAL_TUNNEL_PORT=')));
		v = replace(v, /"/g, '');
		v = replace(v, /'/g, '');
		if (+v > 0) return +v;
	}
	return 17892;
}
function xray_family(proto) {
	return proto == 'vless' || proto == 'socks' || proto == 'http';
}
function cardinal_dest() {
	let port = conf_tunnel_port();
	let addr = trim(getenv('CARDINAL_INTUNNEL') || '');
	if (addr == '') {
		let panel = getenv('VLESS_PANEL_DIR') || '/etc/xray';
		let saved = fs.readfile(panel + '/cardinal-intunnel') || '';
		for (let line in split(saved, '\n')) {
			line = trim(line);
			if (line == '') continue;
			let sp = index(line, ' ');
			if (sp < 0) continue;
			let proto = substr(line, 0, sp);
			if (!xray_family(proto)) continue;
			addr = trim(substr(line, sp + 1));
			if (addr != '') break;
		}
	}
	if (addr == '') addr = '127.0.0.1:' + port;
	return split_host_port(addr, port);
}
function cardinal_rule() {
	let dest = cardinal_dest();
	let host = dest[0], port = dest[1];
	let rule = { type: 'field', inboundTag: [ 'socks' ], network: 'tcp', port: '' + port, outboundTag: 'proxy' };
	if (is_ipv4(host) || is_ipv6(host)) rule.ip = [ host ];
	else rule.domain = [ host ];
	return rule;
}
function rules_for(mode) {
	// SOCKS to the Cardinal in-tunnel address must leave through proxy. geoip:private
	// would otherwise send 127.0.0.1 to the router's own loopback.
	let rules = [
		{ type: 'field', inboundTag: [ 'dns-in' ], outboundTag: 'proxy' },
		cardinal_rule(),
		{ type: 'field', ip: [ 'geoip:private' ], outboundTag: 'direct' }
	];
	if (mode != 'all') {
		push(rules, { type: 'field', domain: [ 'geosite:category-ru', 'regexp:\\.(ru|su|xn--p1ai|xn--d1acj3b|moscow|tatar)$' ], outboundTag: 'direct' });
		push(rules, { type: 'field', ip: [ 'geoip:ru' ], outboundTag: 'direct' });
	}
	push(rules, { type: 'field', network: 'tcp,udp', outboundTag: 'proxy' });
	return rules;
}
function inbounds() {
	let sniff = { enabled: true, destOverride: [ 'http', 'tls', 'quic' ], routeOnly: true };
	return [
		{ tag: 'tproxy', listen: '127.0.0.1', port: 12345, protocol: 'dokodemo-door', settings: { network: 'udp', followRedirect: true }, streamSettings: { sockopt: { tproxy: 'tproxy' } }, sniffing: sniff },
		{ tag: 'redir', listen: '0.0.0.0', port: 12346, protocol: 'dokodemo-door', settings: { network: 'tcp', followRedirect: true }, streamSettings: { sockopt: { tproxy: 'redirect' } }, sniffing: sniff },
		{ tag: 'dns-in', listen: '127.0.0.1', port: 5354, protocol: 'dokodemo-door', settings: { address: '1.1.1.1', port: 53, network: 'tcp,udp' } },
		{ tag: 'socks', listen: '0.0.0.0', port: 10808, protocol: 'socks', settings: { udp: true }, sniffing: sniff },
		{ tag: 'http', listen: '0.0.0.0', port: 10809, protocol: 'http' }
	];
}
function base_cfg(mode, proxy) {
	return {
		log: { loglevel: 'warning' },
		inbounds: inbounds(),
		outbounds: [
			proxy,
			{ tag: 'direct', protocol: 'freedom', streamSettings: { sockopt: { mark: 255 } } }
		],
		routing: { domainStrategy: 'IPIfNonMatch', rules: rules_for(mode) }
	};
}

if (ARGV[0] == '--base') {
	let mode = ARGV[1] || 'ru';
	let proxy = { tag: 'proxy', protocol: 'freedom', streamSettings: { sockopt: { mark: 255 } } };
	print(sprintf("%.2J\n", base_cfg(mode, proxy)));
	exit(0);
}

let link = trim(fs.readfile(ARGV[0]) || '');
let sip = ARGV[1], mode = ARGV[2] || 'ru';
let m = match(link, /^vless:\/\/([^@]+)@(\[[^\]]+\]|[^:\/?#]+):([0-9]+)\/?(\?[^#]*)?(#.*)?$/);
if (!m) die("The link does not look like vless://uuid@host:port?...");
let uuid = dec(m[1]), port = +m[3];
if (!match(uuid, /^[0-9a-fA-F-]{8,}$/)) die("Invalid UUID");
let q = {};
for (let kv in split(substr(m[4] || '?', 1), '&')) {
	if (kv == '') continue;
	let i = index(kv, '=');
	if (i < 0) q[dec(kv)] = ''; else q[dec(substr(kv, 0, i))] = dec(substr(kv, i + 1));
}
let type = q.type || 'tcp', sec = q.security || 'none';
let ss = { network: type, security: sec, sockopt: { mark: 255 } };
if (type == 'xhttp' || type == 'splithttp') {
	ss.network = 'xhttp';
	let x = { path: q.path || '/', mode: q.mode || 'auto' };
	if (q.host) x.host = q.host;
	let extra = {};
	if (q.extra) { try { extra = json(q.extra); } catch (e) { die("The extra field is not JSON"); } }
	if (q.x_padding_bytes && !extra.xPaddingBytes) extra.xPaddingBytes = q.x_padding_bytes;
	if (length(extra)) x.extra = extra;
	ss.xhttpSettings = x;
} else if (type == 'ws') {
	ss.wsSettings = { path: q.path || '/' };
	if (q.host) ss.wsSettings.host = q.host;
} else if (type == 'grpc') {
	ss.grpcSettings = { serviceName: q.serviceName || q.path || '' };
	if (q.mode == 'multi') ss.grpcSettings.multiMode = true;
} else if (type == 'httpupgrade') {
	ss.httpupgradeSettings = { path: q.path || '/' };
	if (q.host) ss.httpupgradeSettings.host = q.host;
} else if (type == 'tcp' || type == 'raw') {
	ss.network = 'raw';
	if (q.headerType == 'http') ss.rawSettings = { header: { type: 'http', request: { path: [ q.path || '/' ], headers: { Host: [ q.host || '' ] } } } };
} else die("Unsupported type=" + type);
if (sec == 'reality') {
	if (!q.pbk) die("reality requires pbk");
	ss.realitySettings = { serverName: q.sni || '', fingerprint: q.fp || 'chrome', publicKey: q.pbk, shortId: q.sid || '', spiderX: q.spx || '' };
} else if (sec == 'tls') {
	ss.tlsSettings = { serverName: q.sni || q.host || '', fingerprint: q.fp || 'chrome' };
	if (q.alpn) ss.tlsSettings.alpn = split(q.alpn, ',');
	if (q.allowInsecure == '1') ss.tlsSettings.allowInsecure = true;
} else if (sec != 'none') die("Unsupported security=" + sec);
// Xray 26.12.22 VLESS outbound: address, port, id, encryption and flow sit
// directly in settings. Vision flow is only valid on TCP/RAW.
let settings = { address: sip, port: port, id: uuid, encryption: q.encryption || 'none' };
if (q.flow && (ss.network == 'tcp' || ss.network == 'raw')) settings.flow = q.flow;
let proxy = { tag: 'proxy', protocol: 'vless', settings: settings, streamSettings: ss };
print(sprintf("%.2J\n", base_cfg(mode, proxy)));
