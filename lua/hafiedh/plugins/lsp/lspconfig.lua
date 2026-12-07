return {
  {
    "neovim/nvim-lspconfig",
    event = { "BufReadPre", "BufNewFile" },

    dependencies = {
      "b0o/schemastore.nvim",
    "Saghen/blink.cmp",
    { "antosha417/nvim-lsp-file-operations", config = true },
    { "folke/neodev.nvim", opts = {} },
  },

  config = function()
    local schemastore = require("schemastore")

    local capabilities = require("blink.cmp").get_lsp_capabilities()

      -- returns true when at least one client attached to `bufnr` advertises `capability`
      local function supports(capability, bufnr)
        for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr or 0 })) do
          if client.server_capabilities[capability] then
            return true
          end
        end
        return false
      end

      -- Telescope picker guarded by an LSP server capability;
      -- falls back to `fallback` picker when unsupported instead of erroring.
      local function lsp_picker(picker, capability, fallback)
        return function()
          local clients = vim.lsp.get_clients({ bufnr = 0 })
          if #clients == 0 then
            vim.notify("No LSP client attached to this buffer", vim.log.levels.WARN)
            return
          end
          if supports(capability, 0) then
            vim.cmd("Telescope " .. picker)
          elseif fallback then
            vim.notify(
              ("LSP server does not support %s, showing %s instead"):format(capability, fallback),
              vim.log.levels.INFO
            )
            vim.cmd("Telescope " .. fallback)
          else
            vim.notify(("LSP server does not support %s"):format(capability), vim.log.levels.WARN)
          end
        end
      end

      -- Fuzzy-search the hover documentation of the symbol under the cursor.
      -- Handy for large JSDoc/TS doc comments where the floating window is cramped.
      local function lsp_hover_picker()
        local bufnr = vim.api.nvim_get_current_buf()
        if #vim.lsp.get_clients({ bufnr = bufnr }) == 0 then
          vim.notify("No LSP client attached to this buffer", vim.log.levels.WARN)
          return
        end

        -- Per-client params: each server may negotiate a different position encoding.
        local function position_params(client)
          return vim.lsp.util.make_position_params(0, client.offset_encoding or "utf-16")
        end

        -- Request from all attached clients and use the first non-empty hover.
        vim.lsp.buf_request_all(bufnr, "textDocument/hover", position_params, function(responses)
          local lines
          for _, response in pairs(responses) do
            if not response.err and response.result and response.result.contents then
              local converted = vim.lsp.util.convert_input_to_markdown_lines(response.result.contents)
              if #converted > 0 then
                lines = converted
                break
              end
            end
          end
          if not lines then
            vim.notify("No hover information for the symbol under the cursor", vim.log.levels.WARN)
            return
          end

          -- LSP hovers are often multi-line; expose each non-empty line as a
          -- searchable entry while the preview shows the full documentation.
          local results = {}
          for _, line in ipairs(lines) do
            if line:match("%S") then
              table.insert(results, line)
            end
          end
          if #results == 0 then
            vim.notify("Hover information is empty", vim.log.levels.WARN)
            return
          end

          local pickers = require("telescope.pickers")
          local finders = require("telescope.finders")
          local previewers = require("telescope.previewers")
          local actions = require("telescope.actions")
          local conf = require("telescope.config").values

          pickers.new({}, {
            prompt_title = "LSP Hover",
            finder = finders.new_table({
              results = results,
              entry_maker = function(line)
                return { value = line, display = line, ordinal = line }
              end,
            }),
            sorter = conf.generic_sorter({}),
            previewer = previewers.new_buffer_previewer({
              title = "LSP Hover",
              define_preview = function(self)
                local buf = self.state.bufnr
                vim.bo[buf].modifiable = true
                vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
                vim.bo[buf].filetype = "markdown"
                vim.bo[buf].modifiable = false
              end,
            }),
            attach_mappings = function(prompt_bufnr)
              actions.select_default:replace(function()
                actions.close(prompt_bufnr)
              end)
              return true
            end,
          }):find()
        end)
      end

      -- Keymaps (LspAttach)
      ----------------------------------------------------------------------
      vim.api.nvim_create_autocmd("LspAttach", {
        group = vim.api.nvim_create_augroup("UserLspConfig", { clear = true }),
        callback = function(ev)
          local opts = { buffer = ev.buf, silent = true }
          local keymap = vim.keymap

          -- Go-to navigation (Telescope pickers keep results searchable)
          keymap.set("n", "gd", lsp_picker("lsp_definitions", "definitionProvider"), {
            buffer = ev.buf,
            silent = true,
            desc = "LSP definitions",
          })
          keymap.set("n", "gD", vim.lsp.buf.declaration, {
            buffer = ev.buf,
            silent = true,
            desc = "LSP declaration",
          })
          keymap.set("n", "gR", lsp_picker("lsp_references", "referencesProvider"), {
            buffer = ev.buf,
            silent = true,
            desc = "LSP references",
          })
          keymap.set(
            "n",
            "gi",
            lsp_picker("lsp_implementations", "implementationProvider", "lsp_references"),
            { buffer = ev.buf, silent = true, desc = "LSP implementations" }
          )
          keymap.set("n", "gT", lsp_picker("lsp_type_definitions", "typeDefinitionProvider"), {
            buffer = ev.buf,
            silent = true,
            desc = "LSP type definitions",
          })
          keymap.set("n", "gs", lsp_picker("lsp_document_symbols", "documentSymbolProvider"), {
            buffer = ev.buf,
            silent = true,
            desc = "LSP document symbols",
          })
          keymap.set("n", "gS", lsp_picker("lsp_workspace_symbols", "workspaceSymbolProvider"), {
            buffer = ev.buf,
            silent = true,
            desc = "LSP workspace symbols",
          })

          -- Hover docs: float (K) or fuzzy-searchable Telescope picker (<leader>lh)
          keymap.set("n", "<leader>lh", lsp_hover_picker, { buffer = ev.buf, silent = true, desc = "LSP hover in Telescope" })
          -- Function usages/references in Telescope (works for JavaScript via ts_ls)
          keymap.set("n", "<leader>lu", lsp_picker("lsp_references", "referencesProvider"), { buffer = ev.buf, silent = true, desc = "LSP usages" })

          keymap.set({ "n", "v" }, "<leader>ca", vim.lsp.buf.code_action, opts)

          keymap.set("n", "<leader>rn", vim.lsp.buf.rename, {
            buffer = ev.buf,
            silent = true,
            desc = "LSP Rename",
          })

          keymap.set("n", "<leader>D", "<cmd>Telescope diagnostics bufnr=0<CR>", opts)
          keymap.set("n", "<leader>d", vim.diagnostic.open_float, opts)
          keymap.set("n", "<leader>qd", function()
            vim.diagnostic.setqflist({ open = true })
          end, { buffer = ev.buf, silent = true, desc = "Diagnostics to quickfix list" })
          keymap.set("n", "[d", vim.diagnostic.goto_prev, opts)
          keymap.set("n", "]d", vim.diagnostic.goto_next, opts)
          keymap.set("n", "K", vim.lsp.buf.hover, opts)
          keymap.set("n", "<leader>rs", "<cmd>LspRestart<CR>", opts)
        end,
      })

      ----------------------------------------------------------------------
      -- Diagnostics
      ----------------------------------------------------------------------
      vim.diagnostic.config({
        signs = {
          text = {
            [vim.diagnostic.severity.ERROR] = "X",
            [vim.diagnostic.severity.WARN]  = "!",
            [vim.diagnostic.severity.HINT]  = "?",
            [vim.diagnostic.severity.INFO]  = "i",
          },
        },
        virtual_text = true,
        underline = true,
        update_in_insert = false,
      })

      ----------------------------------------------------------------------
      -- on_attach
      ----------------------------------------------------------------------
      local on_attach = function(_, _) end

      ----------------------------------------------------------------------
      -- SERVERS
      ----------------------------------------------------------------------
      vim.lsp.config("lua_ls", {
        capabilities = capabilities,
        on_attach = on_attach,
        settings = {
          Lua = {
            diagnostics = { globals = { "vim" } },
          },
        },
      })

      vim.lsp.config("gopls", {
        capabilities = capabilities,
        on_attach = on_attach,
        settings = {
          gopls = {
            completeUnimported = true,
            usePlaceholders = true,
            analyses = { unusedparams = true, shadow = true },
            staticcheck = true,
            gofumpt = true,
          },
        },
      })

      vim.lsp.config("ts_ls", {
        capabilities = capabilities,
        on_attach = on_attach,
        settings = {
          typescript = {
            format = {
              indentSize = 2,
              tabSize = 2,
              semicolons = "insert",
              insertSpaceAfterCommaDelimiter = true,
              insertSpaceAfterSemicolonInForStatements = true,
              insertSpaceAfterOpeningAndBeforeClosingNonemptyParenthesis = false,
              insertSpaceAfterOpeningAndBeforeClosingNonemptyBrackets = false,
              insertSpaceAfterOpeningAndBeforeClosingNonemptyBraces = false,
              insertSpaceAfterOpeningAndBeforeClosingJsxExpressionBraces = false,
              placeOpenBraceOnNewLineForFunctions = false,
              placeOpenBraceOnNewLineForControlBlocks = false,
            },
            suggest = {
              autoImports = true,
              includeCompletionsForModuleExports = true,
              completeFunctionCalls = true,
            },
            preferences = {
              importModuleSpecifier = "relative",
              quoteStyle = "single",
              includePackageJsonAutoImports = "on",
            },
          },
          javascript = {
            format = {
              indentSize = 2,
              tabSize = 2,
              semicolons = "insert",
              insertSpaceAfterCommaDelimiter = true,
              insertSpaceAfterSemicolonInForStatements = true,
              insertSpaceAfterOpeningAndBeforeClosingNonemptyParenthesis = false,
              insertSpaceAfterOpeningAndBeforeClosingNonemptyBrackets = false,
              insertSpaceAfterOpeningAndBeforeClosingNonemptyBraces = false,
              insertSpaceAfterOpeningAndBeforeClosingJsxExpressionBraces = false,
              placeOpenBraceOnNewLineForFunctions = false,
              placeOpenBraceOnNewLineForControlBlocks = false,
            },
            suggest = {
              autoImports = true,
              includeCompletionsForModuleExports = true,
              completeFunctionCalls = true,
            },
            preferences = {
              importModuleSpecifier = "relative",
              quoteStyle = "single",
              includePackageJsonAutoImports = "on",
            },
          },
        },
      })

      vim.lsp.config("jsonls", {
        capabilities = capabilities,
        on_attach = on_attach,
        settings = {
          json = {
            schemas = schemastore.json.schemas(),
            validate = { enable = true },
          },
        },
      })

      vim.lsp.config("yamlls", {
        capabilities = capabilities,
        on_attach = on_attach,
        settings = {
          yaml = {
            schemaStore = { enable = false, url = "" },
            schemas = schemastore.yaml.schemas(),
          },
        },
      })

      vim.lsp.config("pyright", { capabilities = capabilities, on_attach = on_attach })
      vim.lsp.config("dockerls", { capabilities = capabilities, on_attach = on_attach })
      vim.lsp.config("html", { capabilities = capabilities, on_attach = on_attach })
      vim.lsp.config("cssls", { capabilities = capabilities, on_attach = on_attach })
      vim.lsp.config("taplo", { capabilities = capabilities, on_attach = on_attach })

      vim.lsp.config("rust_analyzer", {
        capabilities = capabilities,
        on_attach = on_attach,
        settings = {
          ["rust-analyzer"] = {
            cargo = { allFeatures = true },
            checkOnSave = true,
            check = { command = "clippy" },
            imports = {
              granularity = { group = "module" },
              prefix = "self",
            },
          },
        },
      })

      ----------------------------------------------------------------------
      -- ENABLE
      ----------------------------------------------------------------------
      vim.lsp.enable({
        "lua_ls",
        "gopls",
        "ts_ls",
        "jsonls",
        "yamlls",
        "pyright",
        "dockerls",
        "html",
        "cssls",
        "rust_analyzer",
        "taplo",
      })
    end,
  },
}
