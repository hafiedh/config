-- Browser-based Markdown preview: the only renderer in this setup that can
-- draw mermaid diagrams, KaTeX math and images (render-markdown.nvim is an
-- in-buffer text renderer and cannot).
return {
  "iamcco/markdown-preview.nvim",
  cmd = { "MarkdownPreview", "MarkdownPreviewToggle", "MarkdownPreviewStop" },
  ft = { "markdown" },
  build = "cd app && ./install.sh",
  init = function()
    vim.g.mkdp_filetypes = { "markdown" }
  end,
  config = function()
    vim.g.mkdp_auto_start = 0
    vim.g.mkdp_auto_close = 1
    vim.g.mkdp_echo_preview_url = 1
    vim.g.mkdp_theme = "dark"
  end,
  keys = {
    {
      "<leader>mp",
      "<cmd>MarkdownPreviewToggle<cr>",
      ft = "markdown",
      desc = "Markdown preview in browser (mermaid/math/images)",
    },
    {
      "<leader>mx",
      "<cmd>MarkdownPreviewStop<cr>",
      ft = "markdown",
      desc = "Stop Markdown preview server",
    },
  },
}
