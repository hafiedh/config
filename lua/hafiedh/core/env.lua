-- Keep Neovim's environment in sync with the login shell for Go tooling.
--
-- Two problems hit apps that are not started from an interactive shell:
--   1. goenv's shims (~/.goenv/shims) are only added to PATH by ~/.zshrc, so
--      `go` is not found and nvim-lspconfig's gopls root_dir lookup fails
--      (ENOENT: 'go'), which means gopls never attaches and every
--      :Telescope lsp_* picker reports "server does not support ...".
--   2. A stale GOROOT pointing at a removed Go install (e.g.
--      /opt/homebrew/opt/go/libexec) makes every Go binary fail with
--      "cannot find GOROOT directory".

local uv = vim.uv or vim.loop
local bit = require("bit")

local goenv_root = vim.env.GOENV_ROOT
if not goenv_root or goenv_root == "" then
  goenv_root = vim.fn.expand("~/.goenv")
  if uv.fs_stat(goenv_root) then
    vim.env.GOENV_ROOT = goenv_root
  end
end

-- Only prepend a shims directory we actually own and that nobody else can
-- write to, so we never put a hijackable directory in front of system and
-- mason binaries (`go`, `gopls`, `gofmt`, `dlv`, ...).
local shims = goenv_root .. "/shims"
local stat = uv.fs_stat(shims)

local function on_path(dir)
  for _, entry in ipairs(vim.split(vim.env.PATH or "", ":", { plain = true })) do
    if entry == dir then
      return true
    end
  end
  return false
end

local function trusted_dir(s)
  if not s or s.type ~= "directory" then
    return false
  end
  -- uv.getuid only exists on POSIX; without it we cannot verify ownership
  local uid = uv.getuid and uv.getuid() or nil
  if not uid or s.uid ~= uid then
    return false
  end
  -- reject group/other writable (0o022)
  return bit.band(s.mode or 0, 18) == 0
end

if trusted_dir(stat) and not on_path(shims) then
  local path = vim.env.PATH or ""
  vim.env.PATH = path == "" and shims or (shims .. ":" .. path)
end

local goroot = vim.env.GOROOT
if goroot and goroot ~= "" and not uv.fs_stat(goroot) then
  -- nvim.env.X = nil unsets the variable, which is what the Go toolchain wants
  vim.env.GOROOT = nil
end
