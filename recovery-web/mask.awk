# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO
#
# Masks what identifies a network or opens it, for the support bundle:
#   awk -v lits=FILE -f mask.awk FILE...
# writes each FILE as FILE.masked. IP and MAC addresses and Wi-Fi network names
# become placeholders that stay the same across all the files of one run (ip4-1,
# ip6-1, mac-1, ssid-1); secrets become ***; sudo's COMMAND= and the journal's
# _CMDLINE keep the program and lose its arguments. Loopback and netmasks stay.
#
# lits holds the names and secrets known in advance, one "kind TAB key TAB text"
# per line: kind ssid or secret, key the name a placeholder stands for, text
# what to find. Byte-wise, for mawk.

BEGIN {
	HX = "[0-9a-fA-F]"
	MAC = HX HX
	for (i = 0; i < 5; i++)
		MAC = MAC ":" HX HX
	IP4 = "[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+"
	# Two colons at least, so JSON's ":" between a key and its value is no match.
	IP6 = "[0-9a-fA-F]*:[0-9a-fA-F]*:[0-9a-fA-F:]*"
	nk = split("password passwd passphrase psk secret", KEYS, " ")
	n = 0
	if (lits != "")
		while ((getline l < lits) > 0) {
			split(l, f, "\t")
			if (f[3] == "")
				continue
			n++
			lk[n] = f[1]
			lkey[n] = f[2]
			lt[n] = f[3]
		}
	# Longest first, so a name inside a longer one does not split it.
	for (i = 2; i <= n; i++)
		for (j = i; j > 1 && length(lt[j]) > length(lt[j - 1]); j--) {
			t = lk[j]; lk[j] = lk[j - 1]; lk[j - 1] = t
			t = lkey[j]; lkey[j] = lkey[j - 1]; lkey[j - 1] = t
			t = lt[j]; lt[j] = lt[j - 1]; lt[j - 1] = t
		}
}

FNR == 1 {
	if (out != "")
		close(out)
	out = FILENAME ".masked"
}

{
	s = literals($0)
	s = keyed(s)
	s = command(s)
	s = cmdline(s)
	s = ssids(s)
	s = scan(s, MAC, "mac")
	s = scan(s, IP4, "ip4")
	s = scan(s, IP6, "ip6")
	print s > out
}

function token(kind, key,   k) {
	k = kind SUBSEP key
	if (!(k in TOK))
		TOK[k] = kind "-" (++CNT[kind])
	return TOK[k]
}

# Where the JSON string that s is inside of ends, from i: its closing quote, or
# past the end.
function strend(s, i,   c, len) {
	len = length(s)
	for (; i <= len; i++) {
		c = substr(s, i, 1)
		if (c == "\\")
			i++
		else if (c == "\"")
			return i
	}
	return len + 1
}

function literals(s,   i, p, r, o) {
	for (i = 1; i <= n; i++) {
		if (!index(s, lt[i]))
			continue
		r = lk[i] == "secret" ? "***" : token("ssid", lkey[i])
		o = ""
		while ((p = index(s, lt[i])) > 0) {
			o = o substr(s, 1, p - 1) r
			s = substr(s, p + length(lt[i]))
		}
		s = o s
	}
	return s
}

# password=X, "psk": "X", secret: X and the like.
function keyed(s,   i, k, p, q, start, o, rest) {
	for (i = 1; i <= nk; i++) {
		k = KEYS[i]
		if (!index(tolower(s), k))
			continue
		o = ""
		rest = s
		while ((p = index(tolower(rest), k)) > 0) {
			q = p + length(k)
			if (substr(rest, q, 1) == "\"")
				q++
			while (substr(rest, q, 1) == " ")
				q++
			if (substr(rest, q, 1) !~ /[=:]/) {
				o = o substr(rest, 1, q - 1)
				rest = substr(rest, q)
				continue
			}
			q++
			while (substr(rest, q, 1) == " ")
				q++
			if (substr(rest, q, 2) == "\\\"")
				q += 2
			else if (substr(rest, q, 1) ~ /["']/)
				q++
			start = q
			while (q <= length(rest) && substr(rest, q, 1) !~ /[ \t"',;}\\]/)
				q++
			o = o substr(rest, 1, start - 1) (q > start ? "***" : "")
			rest = substr(rest, q)
		}
		s = o rest
	}
	return s
}

# sudo logs the command it ran with its arguments.
function command(s,   p, q, e, sp) {
	p = index(s, "COMMAND=")
	if (!p)
		return s
	q = p + 8
	e = substr(s, 1, 1) == "{" ? strend(s, q) : length(s) + 1
	sp = index(substr(s, q, e - q), " ")
	if (!sp)
		return s
	return substr(s, 1, q + sp - 2) " [arguments removed]" substr(s, e)
}

# The journal records every writer's whole command line.
function cmdline(s,   p, q, e, sp) {
	p = index(s, "\"_CMDLINE\":\"")
	if (!p)
		return s
	q = p + 12
	e = strend(s, q)
	sp = index(substr(s, q, e - q), " ")
	if (!sp)
		return s
	return substr(s, 1, q + sp - 2) substr(s, e)
}

# SSID 'X', ssid="X" and the like: networks that are only in the logs.
function ssids(s,   o, rest, p, q, open, start, e, json) {
	if (!index(tolower(s), "ssid"))
		return s
	json = substr(s, 1, 1) == "{"
	o = ""
	rest = s
	while ((p = index(tolower(rest), "ssid")) > 0) {
		q = p + 4
		if (substr(rest, q, 1) == "\"")
			q++
		while (substr(rest, q, 1) ~ /[ =:]/)
			q++
		if (substr(rest, q, 2) == "\\\"")
			open = "\\\""
		else if (substr(rest, q, 1) == "'" || (!json && substr(rest, q, 1) == "\""))
			open = substr(rest, q, 1)
		else {
			o = o substr(rest, 1, q - 1)
			rest = substr(rest, q)
			continue
		}
		start = q + length(open)
		e = index(substr(rest, start), open)
		if (e <= 1) {
			o = o substr(rest, 1, start - 1)
			rest = substr(rest, start)
			continue
		}
		o = o substr(rest, 1, start - 1) token("ssid", substr(rest, start, e - 1))
		rest = substr(rest, start + e - 1)
	}
	return o rest
}

# Each match of re that check() accepts, replaced.
function scan(s, re, kind,   o, b, r) {
	o = ""
	while (match(s, re)) {
		b = RSTART > 1 ? substr(s, RSTART - 1, 1) : substr(o, length(o), 1)
		r = check(kind, substr(s, RSTART, RLENGTH), b, substr(s, RSTART + RLENGTH, 1),
			substr(s, RSTART + RLENGTH + 1, 1))
		if (r == "") {
			o = o substr(s, 1, RSTART)
			s = substr(s, RSTART + 1)
			continue
		}
		o = o substr(s, 1, RSTART - 1) r
		s = substr(s, RSTART + RLENGTH)
	}
	return o s
}

# The placeholder for m, found between the characters b and a (then a2), or ""
# to leave it.
function check(kind, m, b, a, a2,   g, n, i, tail) {
	if (kind == "mac") {
		if (b ~ /[0-9a-zA-Z_:]/ || a ~ /[0-9a-zA-Z_:]/)
			return ""
		m = tolower(m)
		if (m == "00:00:00:00:00:00" || m == "ff:ff:ff:ff:ff:ff")
			return ""
		return token("mac", m)
	}
	if (kind == "ip4") {
		if (b ~ /[0-9a-zA-Z_.]/ || a ~ /[0-9a-zA-Z_]/ || (a == "." && a2 ~ /[0-9]/))
			return ""
		split(m, g, ".")
		for (i = 1; i <= 4; i++)
			if (length(g[i]) > 3 || g[i] + 0 > 255)
				return ""
		if (g[1] + 0 == 127 || g[1] + 0 == 255 || m == "0.0.0.0")
			return ""
		return token("ip4", m)
	}
	if (b ~ /[0-9a-zA-Z_.]/ || a ~ /[0-9a-zA-Z_]/ || (a == "." && a2 ~ /[0-9]/) || m !~ /[0-9]/ ||
		index(m, ":::"))
		return ""
	# A colon that ends a sentence is not part of the address.
	tail = ""
	if (m ~ /[0-9a-fA-F]:$/) {
		m = substr(m, 1, length(m) - 1)
		tail = ":"
	}
	n = split(m, g, ":")
	if (n > 8 || (n != 8 && !index(m, "::")))
		return ""
	for (i = 1; i <= n; i++)
		if (length(g[i]) > 4)
			return ""
	if (m == "::1")
		return ""
	return token("ip6", tolower(m)) tail
}
