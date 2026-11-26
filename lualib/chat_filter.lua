-- 聊天敏感词。词库是 UTF-8 文本，一行一个词，空行和 # 开头的行忽略。
-- crab 就地把命中的码点换成 '*'，调用方保存和广播的是替换后的文本。

local crab = require "crab.c"

local WORD_FILES = {
	"res/sensitive_words.txt",
	"../res/sensitive_words.txt",
}

local function codepoints(text)
	local out = {}
	for _, rune in utf8.codes(text) do
		out[#out + 1] = rune
	end
	return out
end

local function word_file()
	for _, path in ipairs(WORD_FILES) do
		local f = io.open(path, "r")
		if f then
			f:close()
			return path
		end
	end
end

local function load_words(path)
	local words = {}
	local f = assert(io.open(path, "r"))
	for line in f:lines() do
		line = line:match("^%s*(.-)%s*$")
		if line ~= "" and line:sub(1, 1) ~= "#" then
			local ok, runes = pcall(codepoints, line)
			if ok and #runes > 0 then
				words[#words + 1] = runes
			end
		end
	end
	f:close()
	return words
end

local M = {word_count = 0}

function M.open()
	local path = word_file()
	local words = path and load_words(path) or {}
	crab.open(words)
	M.word_count = #words
	M.path = path
	return M.word_count
end

-- 非法 UTF-8 原样返回。命中时返回替换后的文本。
function M.mask(text)
	if type(text) ~= "string" or text == "" or not utf8.len(text) then
		return text
	end
	local runes = codepoints(text)
	if not crab.filter(runes) then
		return text
	end
	local chars = {}
	for i, rune in ipairs(runes) do
		chars[i] = utf8.char(rune)
	end
	return table.concat(chars)
end

return M
