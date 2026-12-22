-- GitLab merge request comments inside Neovim.
--
-- Shows the discussions of the current branch's MR as diagnostics on the real
-- files and as boxes in both codediff panes, next to review.nvim's local
-- comments, lists every thread in a Snacks picker, replies to or
-- resolves a thread, and starts new ones (through gitlab-review.nvim). It talks to GitLab only through `glab`, which reuses
-- glab's host and token: no extra auth setup, no Go server to build (unlike
-- gitlab.nvim).
local M = {}

local ns = vim.api.nvim_create_namespace("gitlab_mr")
local box_ns = vim.api.nvim_create_namespace("gitlab_mr_box")
local group = vim.api.nvim_create_augroup("gitlab_mr", { clear = true })
local box_timer = assert(vim.uv.new_timer())
local json_opts = { luanil = { object = true, array = true } }

---@class GitlabMrNote
---@field id integer
---@field author string
---@field body string
---@field created_at string

---@class GitlabMrThread
---@field id string discussion id
---@field notes GitlabMrNote[] human notes only (system notes dropped)
---@field resolvable boolean
---@field resolved boolean
---@field outdated boolean the line changed in a later push of the MR
---@field path? string repo-relative path, nil for general (non-diff) threads
---@field line? integer anchor line (last line of a range) on `side`
---@field start_line? integer first line of a range comment
---@field side? "new"|"old" "old" = a line deleted by the MR
---@field url string

local state = {
  root = nil, ---@type string?
  mr = nil, ---@type table?
  threads = {}, ---@type GitlabMrThread[]
  show_resolved = false,
}

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "GitLab MR" })
end

local function first_line(s)
  return (s or ""):match("^[^\n]*")
end

local function git_root()
  local res = vim.system({ "git", "rev-parse", "--show-toplevel" }, { cwd = vim.fn.getcwd(), text = true }):wait()
  if res.code ~= 0 then
    return nil
  end
  return vim.trim(res.stdout)
end

-- Runs glab asynchronously in `cwd`; on_done gets stdout on success.
local function glab(args, cwd, on_done)
  local cmd = vim.list_extend({ "glab" }, args)
  vim.system(cmd, { cwd = cwd, text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local err = vim.trim(res.stderr ~= "" and res.stderr or res.stdout)
        notify(("glab %s %s failed:\n%s"):format(args[1], args[2] or "", err), vim.log.levels.ERROR)
        return
      end
      on_done(res.stdout)
    end)
  end)
end

local function api_path(suffix)
  return ("projects/%d/merge_requests/%d%s"):format(state.mr.project_id, state.mr.iid, suffix or "")
end

---@return GitlabMrThread[]
local function parse_threads(ndjson, mr)
  local threads = {}
  for line in vim.gsplit(ndjson, "\n", { trimempty = true }) do
    local d = vim.json.decode(line, json_opts)
    local notes, anchor = {}, nil
    for _, n in ipairs(d.notes or {}) do
      if not n.system then
        anchor = anchor or n
        table.insert(notes, {
          id = n.id,
          author = n.author and n.author.username or "?",
          body = n.body or "",
          created_at = n.created_at or "",
        })
      end
    end
    if anchor then
      ---@type GitlabMrThread
      local t = {
        id = d.id,
        notes = notes,
        resolvable = anchor.resolvable == true,
        resolved = anchor.resolved == true,
        outdated = false,
        url = ("%s#note_%d"):format(mr.web_url, notes[1].id),
      }
      local pos = anchor.position
      if pos then
        if pos.new_line then
          t.side, t.path, t.line = "new", pos.new_path, pos.new_line
        elseif pos.old_line then
          t.side, t.path, t.line = "old", pos.old_path, pos.old_line
        else -- file-level comment
          t.side, t.path = "new", pos.new_path or pos.old_path
        end
        local start = pos.line_range and pos.line_range.start
        if start then
          t.start_line = t.side == "new" and start.new_line or start.old_line
        end
        -- GitLab moves a thread's position forward on each push while its
        -- line is unchanged, so a stale head_sha means the line was changed.
        t.outdated = mr.diff_refs ~= nil and pos.head_sha ~= mr.diff_refs.head_sha
      end
      table.insert(threads, t)
    end
  end
  -- Unresolved first, then by file and line, general threads last.
  table.sort(threads, function(a, b)
    if a.resolved ~= b.resolved then
      return not a.resolved
    end
    if (a.path == nil) ~= (b.path == nil) then
      return a.path ~= nil
    end
    if a.path ~= b.path then
      return (a.path or "") < (b.path or "")
    end
    return (a.line or 0) < (b.line or 0)
  end)
  return threads
end

local function find_thread(id)
  for _, t in ipairs(state.threads) do
    if t.id == id then
      return t
    end
  end
end

local function location(t)
  if not t.path then
    return "(general)"
  end
  local prefix = t.side == "old" and "~" or ""
  if not t.line then
    return t.path
  end
  if t.start_line and t.start_line ~= t.line then
    return ("%s:%s%d-%d"):format(t.path, prefix, t.start_line, t.line)
  end
  return ("%s:%s%d"):format(t.path, prefix, t.line)
end

local function status(t)
  if t.resolved then
    return "✓", "DiagnosticHint", "resolved"
  elseif t.outdated then
    return "◐", "DiagnosticInfo", "outdated"
  elseif t.resolvable then
    return "●", "DiagnosticWarn", "unresolved"
  end
  return "○", "Comment", "comment"
end

-- Markdown rendering of a whole thread, for the float and the picker preview.
local function render(t)
  local _, _, label = status(t)
  local tags = { label }
  if t.outdated and not t.resolved then
    tags = { "unresolved", "outdated" }
  end
  if t.side == "old" then
    table.insert(tags, "on a deleted line")
  end
  local lines = { "# " .. location(t), "_" .. table.concat(tags, " · ") .. "_", "" }
  for i, n in ipairs(t.notes) do
    if i > 1 then
      vim.list_extend(lines, { "", "---", "" })
    end
    local date = n.created_at:sub(1, 16):gsub("T", " ")
    table.insert(lines, ("**@%s** · %s"):format(n.author, date))
    table.insert(lines, "")
    vim.list_extend(lines, vim.split(n.body, "\n", { plain = true }))
  end
  return lines
end

local function relpath(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or not state.root or name:match("^%a+://") then
    return nil
  end
  name = vim.uv.fs_realpath(name) or vim.fs.normalize(name)
  local prefix = state.root .. "/"
  if name:sub(1, #prefix) == prefix then
    return name:sub(#prefix + 1)
  end
end

-- Repo-relative path and diff side shown in a buffer.
local function buf_target(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if not name:match("^codediff://") then
    return relpath(buf), "new"
  end
  local root, _, path = require("codediff.core.virtual_file").parse_url(name)
  if root ~= state.root then
    return nil
  end
  local lifecycle = require("codediff.ui.lifecycle")
  local original = lifecycle.get_buffers(lifecycle.find_tabpage_by_buffer(buf) or 0)
  return path, buf == original and "old" or "new"
end

local function threads_for(path, side)
  return vim.tbl_filter(function(t)
    return t.path == path and t.side == side and (state.show_resolved or not t.resolved)
  end, state.threads)
end

local function severity(t)
  if t.resolved then
    return vim.diagnostic.severity.HINT
  elseif t.outdated then
    return vim.diagnostic.severity.INFO
  end
  return vim.diagnostic.severity.WARN
end

-- Threads on deleted lines ("old" side) only exist in codediff's left pane.
local function apply(buf)
  if not state.mr or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local path, side = buf_target(buf)
  if not path then
    return
  end
  local count = vim.api.nvim_buf_line_count(buf)
  local diags = {}
  for _, t in ipairs(threads_for(path, side)) do
    local replies = #t.notes > 1 and (" (+%d)"):format(#t.notes - 1) or ""
    table.insert(diags, {
      lnum = math.min(t.line or 1, count) - 1,
      col = 0,
      severity = severity(t),
      source = "GitLab",
      message = ("@%s: %s%s"):format(t.notes[1].author, first_line(t.notes[1].body), replies),
      user_data = { gitlab_thread = t.id },
    })
  end
  vim.diagnostic.set(ns, buf, diags)
end

-- Line number in `to` of line `line` of `from`, nil if that line was changed.
local function map_line(from, to, line)
  local offset = 0
  for _, hunk in ipairs(vim.text.diff(from, to, { result_type = "indices", indent_heuristic = true })) do
    local start, count, _, to_count = unpack(hunk)
    if count == 0 then
      start = start + 1 -- an insertion is reported on the line before it
    end
    if line < start then
      break
    elseif line < start + count then
      return nil
    end
    offset = offset + to_count - count
  end
  return line + offset
end

-- Line of `to` that codediff shows level with `line` of `from`: changed blocks
-- are aligned from their first line. Can be 0, above the first line.
local function opposite_line(from, to, line)
  local same = map_line(from, to, line)
  if same then
    return same
  end
  for _, hunk in ipairs(vim.text.diff(from, to, { result_type = "indices", indent_heuristic = true })) do
    local start, count, to_start, to_count = unpack(hunk)
    if line >= start and line < start + count then
      return to_count == 0 and to_start or to_start + math.min(line - start, to_count - 1)
    end
  end
  return line
end

-- Word-wraps text to `width` columns: virtual lines are cut, not wrapped.
local function wrap(text, width)
  local lines = {}
  for _, line in ipairs(vim.split(text:gsub("\r", ""):gsub("\t", "  "), "\n", { plain = true })) do
    while vim.fn.strdisplaywidth(line) > width do
      local head = vim.fn.strcharpart(line, 0, width)
      while vim.fn.strdisplaywidth(head) > width do -- wide characters
        head = vim.fn.strcharpart(head, 0, vim.fn.strchars(head) - 1)
      end
      head = head:match("^(.*%S)%s+%S*$") or head
      table.insert(lines, head)
      line = vim.trim(line:sub(#head + 1))
    end
    table.insert(lines, line)
  end
  return lines
end

-- A thread as virtual lines, in the style of review.nvim's comment boxes.
local function box(t, width)
  local hl = t.resolved and "Comment" or "Special"
  local _, _, label = status(t)
  local lines = {}
  for i, n in ipairs(t.notes) do
    if i > 1 then
      vim.list_extend(lines, { "", "↳ @" .. n.author })
    end
    vim.list_extend(lines, wrap(n.body, width))
  end
  if #lines > 20 then
    lines = vim.list_slice(lines, 1, 19)
    table.insert(lines, "… <leader>gmt shows the full thread")
  end
  local header = ("[GITLAB @%s · %s]"):format(t.notes[1].author, label)
  local inner = vim.fn.strdisplaywidth(header)
  for _, l in ipairs(lines) do
    inner = math.max(inner, vim.fn.strdisplaywidth(l))
  end
  local function pad(l, fill)
    return l .. fill:rep(inner - vim.fn.strdisplaywidth(l))
  end
  local virt = { { { "╭─" .. pad(header, "─") .. "─╮", hl } } }
  for _, l in ipairs(lines) do
    table.insert(virt, { { "│ " .. pad(l, " ") .. " │", hl } })
  end
  table.insert(virt, { { "╰" .. ("─"):rep(inner + 2) .. "╯", hl } })
  return virt
end

local function clear_boxes()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    vim.api.nvim_buf_clear_namespace(buf, box_ns, 0, -1)
  end
end

-- Shows the threads as boxes in the current tab's diff, next to review.nvim's
-- local comments. Side by side, the other pane gets as many blank lines so
-- both stay aligned.
local function render_boxes()
  clear_boxes()
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  local tab = vim.api.nvim_get_current_tabpage()
  if not state.mr or not ok or not lifecycle.get_session(tab) then
    return
  end
  local bufs, wins = { lifecycle.get_buffers(tab) }, { lifecycle.get_windows(tab) }
  local inline = lifecycle.get_layout(tab) == "inline"
  local text = {}
  for i = 1, 2 do
    if not bufs[i] or not vim.api.nvim_buf_is_loaded(bufs[i]) then
      return
    end
    text[i] = table.concat(vim.api.nvim_buf_get_lines(bufs[i], 0, -1, false), "\n") .. "\n"
  end
  for i = 1, 2 do
    local buf, win, other = bufs[i], wins[i], 3 - i
    apply(buf)
    local path, side = buf_target(buf)
    local threads = path and win and vim.api.nvim_win_is_valid(win) and threads_for(path, side) or {}
    for _, t in ipairs(threads) do
      local line = math.min(t.line or 1, vim.api.nvim_buf_line_count(buf))
      local virt = box(t, math.max(30, math.min(90, vim.api.nvim_win_get_width(win) - 14)))
      vim.api.nvim_buf_set_extmark(buf, box_ns, line - 1, 0, { virt_lines = virt })
      if not inline then
        local row = opposite_line(text[i], text[other], line)
        local blank = {}
        for _ = 1, #virt do
          table.insert(blank, { { "" } })
        end
        vim.api.nvim_buf_set_extmark(bufs[other], box_ns, math.max(row, 1) - 1, 0, {
          virt_lines = blank,
          virt_lines_above = row == 0,
        })
      end
    end
  end
  require("core.review_folds").open_commented()
end

local function apply_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    apply(buf)
  end
  render_boxes()
end

---Load (or reload) the MR of the current branch, or MR `iid`.
---@param iid? integer|string
---@param on_loaded? fun()
function M.load(iid, on_loaded)
  local root = git_root()
  if not root then
    return notify("Not inside a git repository", vim.log.levels.WARN)
  end
  local args = { "mr", "view", "--output", "json" }
  if iid then
    table.insert(args, 3, tostring(iid))
  end
  glab(args, root, function(out)
    local mr = vim.json.decode(out, json_opts)
    local path = ("projects/%d/merge_requests/%d/discussions?per_page=100"):format(mr.project_id, mr.iid)
    glab({ "api", "--paginate", "--output", "ndjson", path }, root, function(nd)
      state.root, state.mr, state.threads = root, mr, parse_threads(nd, mr)
      vim.api.nvim_clear_autocmds({ group = group })
      vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter" }, {
        group = group,
        callback = function(ev)
          apply(ev.buf)
        end,
      })
      -- Every file shown in the diff view fires at least one of these, some
      -- before the panes are filled, hence the delay.
      vim.api.nvim_create_autocmd("User", {
        group = group,
        pattern = { "CodeDiffOpen", "CodeDiffRender", "CodeDiffFileSelect", "CodeDiffVirtualFileLoaded" },
        callback = function()
          box_timer:start(100, 0, vim.schedule_wrap(render_boxes))
        end,
      })
      vim.api.nvim_create_autocmd("User", { group = group, pattern = "CodeDiffClose", callback = clear_boxes })
      vim.diagnostic.reset(ns)
      apply_all()
      local open = #vim.tbl_filter(function(t)
        return t.resolvable and not t.resolved
      end, state.threads)
      notify(("!%d %s\n%d unresolved / %d threads"):format(mr.iid, mr.title, open, #state.threads))
      if on_loaded then
        on_loaded()
      end
    end)
  end)
end

function M.refresh(on_loaded)
  M.load(state.mr and state.mr.iid, on_loaded)
end

function M.clear()
  state.mr, state.threads = nil, {}
  vim.api.nvim_clear_autocmds({ group = group })
  vim.diagnostic.reset(ns)
  clear_boxes()
end

function M.toggle_resolved()
  state.show_resolved = not state.show_resolved
  apply_all()
  notify(state.show_resolved and "Showing resolved threads" or "Hiding resolved threads")
end

-- Runs fn now if an MR is loaded, else loads the current branch's MR first.
local function ensure(fn)
  if state.mr then
    return fn()
  end
  M.load(nil, fn)
end

local function threads_at_cursor()
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local found = {}
  for _, d in ipairs(vim.diagnostic.get(0, { namespace = ns, lnum = row })) do
    local t = d.user_data and find_thread(d.user_data.gitlab_thread)
    if t then
      table.insert(found, t)
    end
  end
  return found
end

-- Calls fn with the thread on the cursor line (asks when there are several).
local function with_thread(fn)
  ensure(function()
    local ts = threads_at_cursor()
    if #ts == 0 then
      return notify("No MR thread on this line (<leader>gmc lists them all)", vim.log.levels.WARN)
    end
    if #ts == 1 then
      return fn(ts[1])
    end
    vim.ui.select(ts, {
      prompt = "MR thread",
      format_item = function(t)
        return ("@%s: %s"):format(t.notes[1].author, first_line(t.notes[1].body))
      end,
    }, function(t)
      if t then
        fn(t)
      end
    end)
  end)
end

local function show(t)
  vim.lsp.util.open_floating_preview(render(t), "markdown", {
    border = "rounded",
    max_width = 100,
    max_height = 30,
    focus_id = "gitlab_mr_thread",
  })
end

-- A small markdown scratch window; <C-s> submits, q cancels.
local function compose(title, on_submit)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "wipe"
  local width = math.min(90, math.floor(vim.o.columns * 0.7))
  local height = 10
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = (" %s · <C-s> send · q cancel "):format(title),
    title_pos = "center",
  })
  local function submit()
    local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    vim.cmd.stopinsert()
    vim.api.nvim_win_close(win, true)
    if text ~= "" then
      on_submit(text)
    end
  end
  vim.keymap.set({ "n", "i" }, "<C-s>", submit, { buffer = buf, desc = "Send" })
  vim.keymap.set("n", "q", function()
    vim.api.nvim_win_close(win, true)
  end, { buffer = buf, desc = "Cancel" })
  vim.cmd.startinsert()
end

local function reply_to(t)
  compose(("Reply to @%s"):format(t.notes[1].author), function(body)
    local path = api_path(("/discussions/%s/notes"):format(t.id))
    glab({ "api", "--method", "POST", path, "--raw-field", "body=" .. body }, state.root, function()
      notify("Reply posted")
      M.refresh()
    end)
  end)
end

local function toggle_resolve(t)
  if not t.resolvable then
    return notify("This thread can't be resolved", vim.log.levels.WARN)
  end
  local path = api_path(("/discussions/%s"):format(t.id))
  local value = tostring(not t.resolved)
  glab({ "api", "--method", "PUT", path, "--field", "resolved=" .. value }, state.root, function()
    notify(t.resolved and "Thread reopened" or "Thread resolved")
    M.refresh()
  end)
end

function M.show_thread()
  with_thread(show)
end

function M.reply()
  with_thread(reply_to)
end

function M.resolve()
  with_thread(toggle_resolve)
end

-- New comments and suggestions. gitlab-review.nvim provides the compose window
-- and posts the discussion; its own actions only work in unified `diff`
-- buffers, so the position is computed here instead, from the real file or
-- either codediff pane.

-- Runs fn with up-to-date diff refs: a push since the last load moves head_sha.
local function with_fresh_mr(fn)
  if not state.mr then
    return M.load(nil, fn)
  end
  glab({ "mr", "view", tostring(state.mr.iid), "--output", "json" }, state.root, function(out)
    state.mr = vim.json.decode(out, json_opts)
    fn()
  end)
end

local function git(...)
  local res = vim.system({ "git", ... }, { cwd = state.root }):wait()
  return res.code == 0 and res.stdout or nil
end

-- File content at `rev`, normalised to compare with buffer lines.
local function file_at(rev, path)
  local text = git("show", rev .. ":" .. path)
  if not text then
    return ""
  end
  text = text:gsub("\r\n", "\n")
  return (text == "" or text:sub(-1) == "\n") and text or text .. "\n"
end

-- The MR's old and new path of a file, nil if the MR doesn't touch it.
local function mr_paths(refs, path, side)
  local fields = vim.split(git("diff", "--name-status", "-M", "-z", refs.base_sha, refs.head_sha) or "", "\0")
  local i = 1
  while fields[i] and fields[i] ~= "" do
    local renamed = fields[i]:match("^[RC]") ~= nil
    local old, new = fields[i + 1], fields[renamed and i + 2 or i + 1]
    if path == (side == "old" and old or new) then
      return old, new
    end
    i = i + (renamed and 3 or 2)
  end
end

-- gitlab-review contexts for buffer lines first..last, or nil and the reason.
-- Lines are matched against the MR's pushed revisions, so local edits above
-- the cursor don't shift the comment.
local function contexts(buf, first, last)
  local path, side = buf_target(buf)
  if not path then
    return nil, "This buffer is not a file of the MR's repository"
  end
  local refs = state.mr.diff_refs
  if not (git("cat-file", "-e", refs.base_sha) and git("cat-file", "-e", refs.head_sha)) then
    return nil, "The MR's latest commits are not available locally, run git fetch"
  end
  local old_path, new_path = mr_paths(refs, path, side)
  if not old_path then
    return nil, path .. " is not changed by this MR"
  end

  local base, head = file_at(refs.base_sha, old_path), file_at(refs.head_sha, new_path)
  local here, other = head, base
  if side == "old" then
    here, other = base, head
  end
  local shown = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n"

  local function context(line)
    local mine = map_line(shown, here, line)
    if not mine then
      return nil
    end
    local theirs = map_line(here, other, mine)
    local ctx = { old_path = old_path, new_path = new_path }
    if side == "old" then
      ctx.old_line, ctx.new_line = mine, theirs
      ctx.type = theirs and "context" or "deletion"
    else
      ctx.old_line, ctx.new_line = theirs, mine
      ctx.type = theirs and "context" or "addition"
    end
    return ctx, mine
  end

  local from, from_line = context(first)
  local to, to_line = context(last)
  if not from or not to or to_line - from_line ~= last - first then
    return nil, "These lines differ from the MR's latest push (local or unpulled changes)"
  end
  return { from, to, side = side }
end

-- Composes a comment on the cursor line or visual selection.
local function compose_new(make_body)
  local ok, submit = pcall(require, "gitlab-review.actions.submit")
  if not ok then
    return notify("New MR comments need gitlab-review.nvim (Neovim 0.12+)", vim.log.levels.WARN)
  end
  local buf = vim.api.nvim_get_current_buf()
  local first, last = vim.fn.line("v"), vim.fn.line(".")
  if first > last then
    first, last = last, first
  end
  if vim.fn.mode():match("[vV\22]") then
    vim.cmd("normal! \27")
  end

  with_fresh_mr(function()
    local mr = state.mr
    local branch = vim.trim(git("branch", "--show-current") or "")
    if branch ~= mr.source_branch then
      local msg = "Loaded MR !%d is on %s, not the current branch (:Mr load switches to its MR)"
      return notify(msg:format(mr.iid, mr.source_branch), vim.log.levels.WARN)
    end
    local ctxs, err = contexts(buf, first, last)
    if not ctxs then
      return notify(err, vim.log.levels.WARN)
    end
    local body
    if make_body then
      body, err = make_body(ctxs, vim.api.nvim_buf_get_lines(buf, first - 1, last, false))
      if not body then
        return notify(err, vim.log.levels.WARN)
      end
    end
    -- The plugin caches the MR per directory for the whole session, which
    -- would post to the wrong MR after a branch switch: always overwrite it.
    require("gitlab-review.api.fetch_mr_context").cache[vim.fn.getcwd()] = {
      project_id = mr.project_id,
      iid = mr.iid,
      base_sha = mr.diff_refs.base_sha,
      start_sha = mr.diff_refs.start_sha,
      head_sha = mr.diff_refs.head_sha,
    }
    submit.open_comment_window(ctxs[1], first ~= last and ctxs[2] or nil, body)
  end)
end

function M.comment()
  compose_new()
end

function M.suggest()
  compose_new(function(ctxs, lines)
    if ctxs.side == "old" then
      return nil, "Suggestions only work on the new side of the diff"
    end
    local fence = table.concat(lines, "\n"):find("```", 1, true) and "````" or "```"
    -- The thread is anchored on the last line; -N extends it to the selection.
    local body = { ("%ssuggestion:-%d+0"):format(fence, #lines - 1) }
    vim.list_extend(body, lines)
    vim.list_extend(body, { fence, "" })
    return body
  end)
end

-- Opens the thread at the cursor in the browser, or the MR itself.
function M.browse()
  ensure(function()
    local t = threads_at_cursor()[1]
    vim.ui.open(t and t.url or state.mr.web_url)
  end)
end

-- Goes to a line of a file: inside the diff when a review is open and lists
-- the file, else in the file itself (where deleted lines don't exist).
local function goto_line(path, line, side, on_done)
  local function set_cursor()
    pcall(vim.api.nvim_win_set_cursor, 0, { math.min(line, vim.api.nvim_buf_line_count(0)), 0 })
    vim.cmd("normal! zvzz")
    on_done()
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local has_review, hooks = pcall(require, "review.hooks")
  local explorer = has_review and hooks.get_explorer(tab)
  if explorer then
    for _, node in ipairs(require("codediff.ui.explorer.tree").get_all_files(explorer.tree)) do
      if node.data.path == path or (side == "old" and node.data.old_path == path) then
        local lifecycle = require("codediff.ui.lifecycle")
        local pane = side == "old" and 1 or 2
        local function focus()
          local win = select(pane, lifecycle.get_windows(tab))
          if win and vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_set_current_win(win)
            set_cursor()
          end
        end
        local buf = select(pane, lifecycle.get_buffers(tab))
        if buf and vim.api.nvim_buf_is_valid(buf) and buf_target(buf) == path then
          return focus()
        end
        -- Another file loads asynchronously and renders once ready.
        vim.api.nvim_create_autocmd("User", {
          pattern = "CodeDiffRender",
          once = true,
          callback = function()
            vim.defer_fn(focus, 50)
          end,
        })
        return explorer.on_file_select(node.data, { no_jump = true })
      end
    end
    return notify(path .. " is not in this review's file list", vim.log.levels.WARN)
  end
  if side == "old" then
    return on_done()
  end
  vim.cmd.edit(vim.fn.fnameescape(state.root .. "/" .. path))
  set_cursor()
end

local function jump(t)
  local function done()
    vim.schedule(function()
      show(t)
    end)
  end
  if not t.path then
    return done()
  end
  goto_line(t.path, t.line or 1, t.side, done)
end

-- review.nvim's local comments as picker items.
local function local_items()
  local ok, store = pcall(require, "review.store")
  if not ok then
    return {}
  end
  store.load()
  return vim.tbl_map(function(c)
    local where = location({
      path = c.file,
      side = c.side or "new",
      line = c.line > 0 and (c.line_end or c.line) or nil,
      start_line = c.line_end and c.line or nil,
    })
    return {
      text = ("%s local %s %s"):format(where, c.type, c.text),
      comment = c,
      where = where,
      preview = { text = ("# %s\n_local %s_\n\n%s"):format(where, c.type, c.text), ft = "markdown", loc = false },
    }
  end, store.get_all())
end

function M.list()
  ensure(function()
    local items = {}
    for _, t in ipairs(state.threads) do
      if state.show_resolved or not t.resolved then
        table.insert(items, {
          text = ("%s %s %s"):format(location(t), t.notes[1].author, t.notes[1].body),
          thread = t,
          preview = { text = table.concat(render(t), "\n"), ft = "markdown", loc = false },
        })
      end
    end
    vim.list_extend(items, local_items())
    if #items == 0 then
      return notify("No open threads or local comments (<leader>gmh shows resolved ones)")
    end
    Snacks.picker.pick({
      title = ("MR !%d threads and local comments"):format(state.mr.iid),
      items = items,
      preview = "preview",
      format = function(item)
        if item.comment then
          return {
            { "✎ ", "DiagnosticInfo" },
            { item.where, "Directory" },
            { "  local " .. item.comment.type .. " ", "DiagnosticInfo" },
            { first_line(item.comment.text) },
          }
        end
        local t = item.thread
        local icon, hl = status(t)
        return {
          { icon .. " ", hl },
          { location(t), "Directory" },
          { "  @" .. t.notes[1].author .. " ", "Special" },
          { first_line(t.notes[1].body) },
          { #t.notes > 1 and (" (+%d)"):format(#t.notes - 1) or "", "Comment" },
        }
      end,
      confirm = function(picker, item)
        picker:close()
        if item and item.comment then
          local c = item.comment
          goto_line(c.file, math.max(c.line, 1), c.side or "new", function() end)
        elseif item then
          jump(item.thread)
        end
      end,
    })
  end)
end

-- Reviews the current branch's MR: diff from the merge base with the MR's
-- target branch to the working tree (real buffers, so LSP works), in
-- review.nvim, with the MR threads loaded as diagnostics.
function M.review()
  M.load(nil, function()
    local mr = state.mr
    vim.system({ "git", "fetch", "origin", mr.target_branch }, { cwd = state.root, text = true }, function(res)
      vim.schedule(function()
        if res.code ~= 0 then
          notify("git fetch failed, using the local origin/" .. mr.target_branch, vim.log.levels.WARN)
        end
        local branch = vim.trim(vim.system({ "git", "branch", "--show-current" }, { cwd = state.root }):wait().stdout)
        require("review").open_branch(branch, "origin/" .. mr.target_branch)
      end)
    end)
  end)
end

local subcommands = {
  load = function(args)
    M.load(args[1])
  end,
  refresh = function()
    M.refresh()
  end,
  review = M.review,
  list = M.list,
  thread = M.show_thread,
  reply = M.reply,
  comment = M.comment,
  suggest = M.suggest,
  resolve = M.resolve,
  browse = M.browse,
  toggle = M.toggle_resolved,
  clear = M.clear,
}

vim.api.nvim_create_user_command("Mr", function(opts)
  local name = opts.fargs[1] or "list"
  local fn = subcommands[name]
  if not fn then
    return notify("Unknown subcommand: " .. name, vim.log.levels.ERROR)
  end
  fn({ unpack(opts.fargs, 2) })
end, {
  nargs = "*",
  desc = "GitLab MR comments",
  complete = function(lead, line)
    if #vim.split(line, "%s+", { trimempty = true }) > 2 then
      return {}
    end
    return vim.tbl_filter(function(c)
      return c:find(lead, 1, true) == 1
    end, vim.tbl_keys(subcommands))
  end,
})

return M
