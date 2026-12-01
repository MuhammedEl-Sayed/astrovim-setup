return {
  "AstroNvim/astrocommunity",
  { import = "astrocommunity.motion.mini-move" },
  {
    "echasnovski/mini.icons",
    lazy = false,
    priority = 1000,
    config = function(_, opts) require("mini.icons").setup(opts) end,
  },
}
