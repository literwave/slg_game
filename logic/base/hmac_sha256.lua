-- Pure Lua 5.4 SHA-256 & HMAC-SHA256 (FIPS 180-4 / RFC 2104)
-- 用于校验 GM 后台 X-GM-Sign = hex(HMAC-SHA256(secret, timestamp .. body))
-- 同时兼容 Skynet 的 Import()（模块环境导出）与标准 require()/dofile()（返回表）

local K = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function rrot(x, n)
	return ((x >> n) | (x << (32 - n))) & 0xffffffff
end

function sha256_raw(msg)
	msg = tostring(msg or "")
	local bit_len = #msg * 8
	local pad_len = (56 - (#msg + 1) % 64) % 64
	local padded = msg .. "\x80" .. string.rep("\0", pad_len) .. string.pack(">I8", bit_len)

	local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
	local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
	local w = {}

	for offset = 1, #padded, 64 do
		for i = 1, 16 do
			w[i] = string.unpack(">I4", padded, offset + (i - 1) * 4)
		end
		for i = 17, 64 do
			local v15 = w[i - 15]
			local s0 = rrot(v15, 7) ~ rrot(v15, 18) ~ (v15 >> 3)
			local v2 = w[i - 2]
			local s1 = rrot(v2, 17) ~ rrot(v2, 19) ~ (v2 >> 10)
			w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff
		end

		local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
		for i = 1, 64 do
			local S1 = rrot(e, 6) ~ rrot(e, 11) ~ rrot(e, 25)
			local ch = (e & f) ~ ((~e & 0xffffffff) & g)
			local temp1 = (h + S1 + ch + K[i] + w[i]) & 0xffffffff
			local S0 = rrot(a, 2) ~ rrot(a, 13) ~ rrot(a, 22)
			local maj = (a & b) ~ (a & c) ~ (b & c)
			local temp2 = (S0 + maj) & 0xffffffff

			h = g
			g = f
			f = e
			e = (d + temp1) & 0xffffffff
			d = c
			c = b
			b = a
			a = (temp1 + temp2) & 0xffffffff
		end

		h0 = (h0 + a) & 0xffffffff
		h1 = (h1 + b) & 0xffffffff
		h2 = (h2 + c) & 0xffffffff
		h3 = (h3 + d) & 0xffffffff
		h4 = (h4 + e) & 0xffffffff
		h5 = (h5 + f) & 0xffffffff
		h6 = (h6 + g) & 0xffffffff
		h7 = (h7 + h) & 0xffffffff
	end

	return string.pack(">I4I4I4I4I4I4I4I4", h0, h1, h2, h3, h4, h5, h6, h7)
end

function to_hex(raw)
	return (raw:gsub(".", function(ch)
		return string.format("%02x", ch:byte())
	end))
end

function sha256_hex(msg)
	return to_hex(sha256_raw(msg))
end

function hmac_sha256_raw(key, msg)
	key = tostring(key or "")
	msg = tostring(msg or "")
	if #key > 64 then
		key = sha256_raw(key)
	end
	if #key < 64 then
		key = key .. string.rep("\0", 64 - #key)
	end
	local ipad, opad = {}, {}
	for i = 1, 64 do
		local b = key:byte(i)
		ipad[i] = string.char(b ~ 0x36)
		opad[i] = string.char(b ~ 0x5c)
	end
	local inner = sha256_raw(table.concat(ipad) .. msg)
	return sha256_raw(table.concat(opad) .. inner)
end

function hmac_sha256_hex(key, msg)
	return to_hex(hmac_sha256_raw(key, msg))
end

function secure_compare(a, b)
	if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then
		return false
	end
	local diff = 0
	for i = 1, #a do
		diff = diff | (a:byte(i) ~ b:byte(i))
	end
	return diff == 0
end

return {
	sha256_raw = sha256_raw,
	to_hex = to_hex,
	sha256_hex = sha256_hex,
	hmac_sha256_raw = hmac_sha256_raw,
	hmac_sha256_hex = hmac_sha256_hex,
	secure_compare = secure_compare,
}
