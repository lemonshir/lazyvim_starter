local M = {}

local shared_terminal
local last_project
local request = 0
local cancel_lookup

local function invalidate_lookup()
  request = request + 1
  if cancel_lookup then
    cancel_lookup()
    cancel_lookup = nil
  end
end

vim.api.nvim_create_autocmd("DirChanged", {
  group = vim.api.nvim_create_augroup("codex_project_lookup", { clear = true }),
  callback = invalidate_lookup,
})

local function list_conversations(project, callback)
  local threads = {}
  local seen_ids = {}
  local partial = ""
  local finished = false
  local id = 0
  local job

  local function finish(result, err)
    if finished then
      return
    end
    finished = true
    if job and job > 0 then
      vim.fn.chanclose(job, "stdin")
      vim.fn.jobstop(job)
    end
    callback(result, err)
  end

  local function send(method, params, message_id)
    vim.fn.chansend(job, vim.json.encode({ method = method, params = params, id = message_id }) .. "\n")
  end

  local function next_page(cursor)
    id = id + 1
    send("thread/list", { cwd = project, cursor = cursor, sortKey = "updated_at" }, id)
  end

  job = vim.fn.jobstart({ "codex", "app-server", "--listen", "stdio://" }, {
    cwd = project,
    on_stdout = function(_, lines)
      if finished then
        return
      end
      lines[1] = partial .. lines[1]
      partial = table.remove(lines)
      for _, line in ipairs(lines) do
        local ok, message = pcall(vim.json.decode, line)
        if ok and type(message) == "table" and message.id == id then
          if message.error then
            finish(nil, message.error.message or "Codex returned an error")
            return
          end
          if id == 0 then
            send("initialized", vim.empty_dict())
            next_page()
          elseif type(message.result) == "table" and type(message.result.data) == "table" then
            for _, thread in ipairs(message.result.data) do
              if not seen_ids[thread.id] then
                seen_ids[thread.id] = true
                threads[#threads + 1] = thread
              end
            end
            local cursor = message.result.nextCursor
            if type(cursor) == "string" and cursor ~= "" then
              next_page(cursor)
            else
              finish(threads)
              return
            end
          else
            finish(nil, "Invalid conversation list from Codex")
            return
          end
        end
      end
    end,
    on_exit = function(_, code)
      job = nil
      finish(nil, "Codex app server exited before replying (code " .. code .. ")")
    end,
  })
  if job <= 0 then
    finish(nil, "Could not start the Codex app server")
    return
  end

  send("initialize", { clientInfo = { name = "neovim_codex_project", version = "1" } }, id)
  vim.defer_fn(function()
    finish(nil, "Codex conversation lookup timed out")
  end, 10000)
  return function()
    finish()
  end
end

local function copy_command(command, instructions, submitted)
  local provider = vim.fn["provider#clipboard#Executable"]()
  local copied = provider ~= "" and vim.fn.setreg("+", command, "v") == 0
  local message
  if copied and (provider ~= "pbcopy" or vim.v.shell_error == 0) then
    message = "Copied `" .. command .. "` to the clipboard."
  elseif submitted then
    message = "`" .. command .. "`"
  else
    message = "Enter `" .. command .. "` in Codex."
  end
  vim.notify(instructions .. "\n" .. message, vim.log.levels.INFO, { timeout = 5000 })
end

local function submit_resume(terminal, id)
  if #id ~= 36 or not id:match("^%x+%-%x+%-%x+%-%x+%-%x+$") then
    return false
  end
  if not terminal:is_running() or not terminal:is_focused() or vim.fn.mode() ~= "t" then
    return false
  end

  -- Inspect the live cursor row so scrollback and open dialogs cannot be mistaken for the prompt.
  local row, col = unpack(vim.api.nvim_win_get_cursor(terminal.win))
  local lines = vim.api.nvim_buf_get_lines(
    terminal.buf,
    row - 1,
    math.min(row + 5, vim.api.nvim_buf_line_count(terminal.buf)),
    false
  )
  local prefix = (lines[1] or ""):match("^(%s*› +)Ask Codex to do anything%s*$")
  if not prefix or col ~= #prefix then
    return false
  end

  local footer = table.concat(lines, "\n", 2)
  if footer:match("%f[%w]NORMAL%f[%W]") then
    return false
  end
  if not footer:find("·%s*Ready%s*·") then
    return false, footer:find("·%s*Starting%s*·") ~= nil
  end

  local sent = pcall(vim.api.nvim_chan_send, terminal.job, "\027[200~/resume " .. id .. "\027[201~\r")
  return sent
end

--- Focus the shared Codex terminal and resume a saved conversation when the Neovim project changes.
--- Copy the resume command for manual use when the Codex prompt cannot accept it automatically.
function M.focus()
  local session = require("sidekick.cli.session")
  local project = session.cwd()
  invalidate_lookup()
  local current_request = request

  if not shared_terminal or not shared_terminal:is_running() then
    shared_terminal = nil
    for _, terminal in ipairs(require("sidekick.cli.terminal").sessions()) do
      if terminal.tool.name == "codex" and terminal:is_running() then
        if not shared_terminal or terminal:is_focused() or terminal.atime > shared_terminal.atime then
          shared_terminal = terminal
        end
        if terminal:is_focused() then
          break
        end
      end
    end

    if not shared_terminal then
      if vim.fn.executable("codex") ~= 1 then
        vim.notify("Codex executable not found", vim.log.levels.WARN)
        return
      end
      session.setup()
      session.attached()
      shared_terminal = session.attach(session.new({ tool = "codex", cwd = project, backend = "terminal" }))
      if not shared_terminal:is_running() then
        shared_terminal = nil
        return
      end
    end
    last_project = shared_terminal.cwd
  end

  local terminal = shared_terminal
  if terminal:is_focused() then
    terminal:blur()
  elseif project == last_project then
    terminal:focus()
  else
    local function is_current()
      return request == current_request and session.cwd() == project and terminal:is_running()
    end

    cancel_lookup = list_conversations(project, function(threads, err)
      if not is_current() then
        return
      end
      cancel_lookup = nil
      if err then
        vim.notify(err, vim.log.levels.WARN)
        return
      end

      local function use(thread)
        if not is_current() then
          return
        end
        last_project = project
        terminal:focus()
        if thread then
          local deadline = vim.uv.now() + 4000
          local function resume_when_ready()
            if not is_current() then
              return
            end
            local submitted, starting = submit_resume(terminal, thread.id)
            if starting and vim.uv.now() < deadline then
              vim.defer_fn(resume_when_ready, 100)
              return
            end
            local instructions = submitted and "Submitted the resume command in Codex."
              or "Submit the resume command in Codex."
            copy_command(
              "/resume " .. thread.id,
              instructions .. "Choose the saved directory if prompted.",
              submitted
            )
          end
          -- Let Sidekick enter terminal input mode before inspecting the live cursor.
          vim.defer_fn(resume_when_ready, 30)
        else
          copy_command(
            "/cd " .. project,
            "Run `/new` in Codex first and choose the current checkout if prompted. \nThen submit the directory command."
          )
        end
      end

      if #threads <= 1 then
        use(threads[1])
      else
        vim.ui.select(threads, {
          prompt = "Resume Codex conversation",
          format_item = function(thread)
            local title = thread.name or thread.preview
            return title and title ~= "" and title:gsub("%s+", " ") or thread.id
          end,
        }, function(thread)
          if thread then
            use(thread)
          end
        end)
      end
    end)
  end
end

return M
