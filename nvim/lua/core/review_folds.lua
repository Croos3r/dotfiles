-- The diff view folds everything but the hunks (codediff's compact mode), which
-- would also hide comments left outside of them: open the folds holding one.
local M = {}

-- Local comments, GitLab threads, and the blank lines that keep the other pane
-- aligned with either.
local namespaces = { "review", "review_padding", "gitlab_mr_box" }

function M.open_commented()
  local lifecycle = require("codediff.ui.lifecycle")
  local tab = vim.api.nvim_get_current_tabpage()
  if not lifecycle.get_session(tab) then
    return
  end
  for _, win in ipairs({ lifecycle.get_windows(tab) }) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_call(win, function()
        for _, name in ipairs(namespaces) do
          local ns = vim.api.nvim_create_namespace(name)
          for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { type = "virt_lines" })) do
            if vim.fn.foldclosed(mark[2] + 1) ~= -1 then
              vim.cmd(("silent! %dfoldopen"):format(mark[2] + 1))
            end
          end
        end
      end)
    end
  end
end

return M
