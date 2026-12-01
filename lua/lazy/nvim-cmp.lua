return {
	dir = vim.fn.stdpath("config") .. "/plugins/nvim-cmp",

	dependencies = {
		{
			dir = vim.fn.stdpath("config") .. "/plugins/LuaSnip",
		},
		{
			dir = vim.fn.stdpath("config") .. "/plugins/cmp_luasnip",
		},
		{
			dir = vim.fn.stdpath("config") .. "/plugins/cmp-nvim-lsp",
		},
		{
			dir = vim.fn.stdpath("config") .. "/plugins/cmp-path",
		},
		{
			dir = vim.fn.stdpath("config") .. "/plugins/friendly-snippets",
		},
	},

	config = function()
		local cmp = require("cmp")
		local luasnip = require("luasnip")
		require("luasnip.loaders.from_vscode").lazy_load()
		luasnip.config.setup({})

		cmp.setup({
			snippet = {
				expand = function(args)
					luasnip.lsp_expand(args.body)
				end,
			},
			completion = {
				completeopt = "menu,menuone,noinsert",
			},
			mapping = cmp.mapping.preset.insert({
				["<Down>"] = cmp.mapping.select_next_item(),
				["<Up>"] = cmp.mapping.select_prev_item(),
				["<C-b>"] = cmp.mapping.scroll_docs(-4),
				["<C-f>"] = cmp.mapping.scroll_docs(4),
				-- ["<Right>"] = cmp.mapping.complete {},
				["<Right>"] = cmp.mapping.confirm({
					behavior = cmp.ConfirmBehavior.Replace,
					select = true,
				}),
				-- ["<Tab>"] = cmp.mapping(function(fallback)
				--     if cmp.visible() then
				--         cmp.select_next_item()
				--     elseif luasnip.expand_or_locally_jumpable() then
				--         luasnip.expand_or_jump()
				--     else
				--         fallback()
				--     end
				-- end, { "i", "s" }),
				-- ["<S-Tab>"] = cmp.mapping(function(fallback)
				--     if cmp.visible() then
				--         cmp.select_prev_item()
				--     elseif luasnip.locally_jumpable(-1) then
				--         luasnip.jump(-1)
				--     else
				--         fallback()
				--     end
				-- end, { "i", "s" }),
			}),
			sources = {
				{ name = "nvim_lsp" },
				{ name = "merlin" },
				{ name = "luasnip" },
				{ name = "path" },
			},
		})
	end,
}
