local function mr(fn)
  return function()
    require("core.gitlab_mr")[fn]()
  end
end

return {
  -- VSCode-style diff. When one side is the working tree, that pane is the
  -- real file buffer, so LSP attaches (gd, grr, K, diagnostics). Revision
  -- panes are virtual and get Tree-sitter only.
  {
    "esmuellert/codediff.nvim",
    version = "*",
    cmd = "CodeDiff",
    opts = {
      -- Directory tree instead of a flat file list; `i` in the panel toggles.
      explorer = { view_mode = "tree" },
      -- Only the hunks and some context; zo/za expands a gap, zR all of them,
      -- `gc` toggles.
      diff = { compact = true, compact_context_lines = 5 },
    },
    init = function()
      vim.api.nvim_create_autocmd("User", {
        group = vim.api.nvim_create_augroup("review_folds", { clear = true }),
        pattern = "CodeDiffRender",
        callback = function()
          -- After review.nvim has drawn its comments (50-100 ms).
          vim.defer_fn(function() require("core.review_folds").open_commented() end, 200)
        end,
      })
    end,
  },

  -- tuicr-style review on top of codediff: comments on lines/ranges, typed
  -- (note/suggestion/issue/praise), files marked as reviewed, then exported
  -- as markdown to the clipboard or sent to sidekick.
  -- Prefix is <leader>v, not the plugin's default <leader>r, because
  -- <leader>rn is LSP rename here.
  {
    "georgeguimaraes/review.nvim",
    version = "*",
    dependencies = { "esmuellert/codediff.nvim", "MunifTanjim/nui.nvim" },
    -- Loaded shortly after startup so notes from earlier sessions show up.
    event = "VeryLazy",
    -- Also on command, for `nvim -c Review` (lazygit's R key): -c runs earlier.
    cmd = "Review",
    opts = {},
    keys = {
      { "<leader>vv", "<cmd>Review<cr>", desc = "Review working tree" },
      { "<leader>vb", "<cmd>Review branch<cr>", desc = "Review branch" },
      { "<leader>vc", "<cmd>Review commits<cr>", desc = "Review commits" },
      -- `:` rather than <cmd> so visual mode becomes :'<,'>Review note.
      { "<leader>vn", ":Review note<cr>", mode = { "n", "x" }, desc = "Review: note here" },
      { "<leader>ve", "<cmd>Review edit<cr>", desc = "Review: edit comment" },
      { "<leader>vd", "<cmd>Review delete<cr>", desc = "Review: delete comment" },
      { "<leader>vl", "<cmd>Review list<cr>", desc = "Review: list comments" },
      { "<leader>vp", "<cmd>Review preview<cr>", desc = "Review: preview export" },
      { "<leader>vx", "<cmd>Review export<cr>", desc = "Review: export to clipboard" },
      { "<leader>vs", "<cmd>Review sidekick<cr>", desc = "Review: send to sidekick" },

      -- GitLab MR threads (core/gitlab_mr.lua, through glab).
      { "<leader>gmr", mr("review"), desc = "MR: review (diff + threads)" },
      { "<leader>gmc", mr("list"), desc = "MR: list threads" },
      { "<leader>gml", mr("refresh"), desc = "MR: (re)load threads" },
      { "<leader>gmt", mr("show_thread"), desc = "MR: show thread at cursor" },
      { "<leader>gma", mr("reply"), desc = "MR: reply to thread" },
      { "<leader>gmn", mr("comment"), mode = { "n", "x" }, desc = "MR: new comment on line/selection" },
      { "<leader>gms", mr("suggest"), mode = { "n", "x" }, desc = "MR: suggest change on line/selection" },
      { "<leader>gmx", mr("resolve"), desc = "MR: resolve/reopen thread" },
      { "<leader>gmo", mr("browse"), desc = "MR: open in browser" },
      { "<leader>gmh", mr("toggle_resolved"), desc = "MR: show/hide resolved" },
      { "<leader>gmq", mr("clear"), desc = "MR: clear threads" },
    },
  },

  -- Compose window and posting for new MR comments, driven by
  -- core/gitlab_mr.lua, which loads it on demand. Pre-alpha, and we rely on
  -- its internals, so it is pinned: check <leader>gmn after bumping.
  {
    "cherryramatisdev/gitlab-review.nvim",
    commit = "21c5af483a576eb9f196fc1cc33430762c7db522",
    cond = vim.fn.has("nvim-0.12") == 1,
    lazy = true,
    opts = {},
  },
}
