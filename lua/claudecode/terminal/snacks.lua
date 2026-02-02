---Snacks.nvim terminal provider for Claude Code.
---@module 'claudecode.terminal.snacks'

local M = {}

local snacks_available, Snacks = pcall(require, "snacks")
local utils = require("claudecode.utils")
local terminal = nil

--- @return boolean
local function is_available()
  return snacks_available and Snacks and Snacks.terminal ~= nil
end

---Setup event handlers for terminal instance
---@param term_instance table The Snacks terminal instance
---@param config table Configuration options
local function setup_terminal_events(term_instance, config)
  local logger = require("claudecode.logger")

  -- Handle command completion/exit - only if auto_close is enabled
  if config.auto_close then
    term_instance:on("TermClose", function()
      if vim.v.event.status ~= 0 then
        logger.error("terminal", "Claude exited with code " .. vim.v.event.status .. ".\nCheck for any errors.")
      end

      -- Clean up
      terminal = nil
      vim.schedule(function()
        term_instance:close({ buf = true })
        vim.cmd.checktime()
      end)
    end, { buf = true })
  end

  -- Handle buffer deletion
  term_instance:on("BufWipeout", function()
    logger.debug("terminal", "Terminal buffer wiped")
    terminal = nil
  end, { buf = true })
end

---Builds Snacks terminal options with focus control
---@param config ClaudeCodeTerminalConfig Terminal configuration
---@param env_table table Environment variables to set for the terminal process
---@param focus boolean|nil Whether to focus the terminal when opened (defaults to true)
---@return snacks.terminal.Opts opts Snacks terminal options with start_insert/auto_insert controlled by focus parameter
local function build_opts(config, env_table, focus)
  focus = utils.normalize_focus(focus)
  return {
    env = env_table,
    cwd = config.cwd,
    start_insert = false,
    auto_insert = false,
    auto_close = false,
    win = vim.tbl_deep_extend("force", {
      position = config.split_side,
      width = config.split_width_percentage,
      height = 0,
      relative = "editor",
      on_win = focus
          and function(self)
            -- Scroll to bottom so viewport shows latest terminal output.
            local lc = vim.api.nvim_buf_line_count(self.buf)
            if lc > 0 then
              pcall(vim.api.nvim_win_set_cursor, self.win, { lc, 0 })
            end
            -- Defer startinsert: entering terminal mode during show() while
            -- a pty resize is in flight causes the first character of Claude
            -- CLI's placeholder text to leak as input.
            vim.defer_fn(function()
              if self:win_valid() and self:buf_valid() and vim.api.nvim_get_current_buf() == self.buf then
                vim.cmd.startinsert()
              end
            end, 50)
          end
        or nil,
      keys = {
        claude_new_line = {
          "<S-CR>",
          function()
            vim.api.nvim_feedkeys("\\", "t", true)
            vim.defer_fn(function()
              vim.api.nvim_feedkeys("\r", "t", true)
            end, 10)
          end,
          mode = "t",
          desc = "New line",
        },
      },
    } --[[@as snacks.win.Config]], config.snacks_win_opts or {}),
  } --[[@as snacks.terminal.Opts]]
end

---Patch a floating terminal to hide/show via nvim_win_set_config instead of
---destroying and recreating the window. Destroying the window sends SIGWINCH
---to the pty, which makes Claude CLI re-render its TUI. That re-render during
---window creation causes two bugs:
---  1. "T" character leak — the first char of placeholder text leaks as input
---  2. Viewport climbing — cursor drifts up one row per toggle cycle
---
---Using {hide=true/false} keeps the window alive (invisible), so no pty resize
---occurs. Requires Neovim >= 0.10 for the hide window config field.
---@param term_instance table The Snacks terminal instance to patch
local function patch_floating_toggle(term_instance)
  if vim.fn.has("nvim-0.10") ~= 1 then
    return
  end

  if not term_instance.win or not vim.api.nvim_win_is_valid(term_instance.win) then
    return
  end

  local win_config = vim.api.nvim_win_get_config(term_instance.win)
  if not win_config.relative or win_config.relative == "" then
    return -- not a floating window, no patch needed
  end

  local logger = require("claudecode.logger")
  logger.debug("terminal", "Patching floating terminal for hide-based toggle")

  local orig_win_valid = term_instance.win_valid
  local orig_hide = term_instance.hide
  local orig_show = term_instance.show

  --- Check whether the floating window exists but is config-hidden.
  local function is_hidden()
    if not term_instance.win or not vim.api.nvim_win_is_valid(term_instance.win) then
      return false
    end
    local cfg = vim.api.nvim_win_get_config(term_instance.win)
    return cfg.hide == true
  end

  -- A config-hidden window should be treated as "not valid" so that the
  -- existing toggle logic takes the "terminal not visible" branch.
  function term_instance:win_valid()
    if is_hidden() then
      return false
    end
    return orig_win_valid(self)
  end

  --- Hide or show the backdrop window that Snacks places behind the float.
  local function set_backdrop_hidden(self, hidden)
    if self.backdrop and self.backdrop.win and vim.api.nvim_win_is_valid(self.backdrop.win) then
      vim.api.nvim_win_set_config(self.backdrop.win, { hide = hidden })
    end
  end

  function term_instance:hide()
    if self.win and vim.api.nvim_win_is_valid(self.win) and not is_hidden() then
      logger.debug("terminal", "Float: hiding window via config")
      set_backdrop_hidden(self, true)
      vim.api.nvim_win_set_config(self.win, { hide = true })
      -- Neovim auto-focuses another window when the current one is hidden;
      -- fall back to wincmd if that did not happen.
      if vim.api.nvim_get_current_win() == self.win then
        pcall(vim.cmd, "wincmd p")
      end
      return self
    end
    return orig_hide(self)
  end

  function term_instance:show()
    if is_hidden() then
      logger.debug("terminal", "Float: showing window via config")
      vim.api.nvim_win_set_config(self.win, { hide = false })
      set_backdrop_hidden(self, false)
      self:focus()
      vim.cmd.startinsert()
      return self
    end
    -- Window was truly closed (not just hidden) — fall back to Snacks' show
    -- which recreates the window.
    return orig_show(self)
  end

  function term_instance:toggle()
    if self.win and vim.api.nvim_win_is_valid(self.win) and not is_hidden() then
      return self:hide()
    else
      return self:show()
    end
  end
end

function M.setup()
  -- No specific setup needed for Snacks provider
end

---Open a terminal using Snacks.nvim
---@param cmd_string string
---@param env_table table
---@param config ClaudeCodeTerminalConfig
---@param focus boolean?
function M.open(cmd_string, env_table, config, focus)
  if not is_available() then
    vim.notify("Snacks.nvim terminal provider selected but Snacks.terminal not available.", vim.log.levels.ERROR)
    return
  end

  focus = utils.normalize_focus(focus)

  if terminal and terminal:buf_valid() then
    if not terminal:win_valid() then
      -- Terminal is hidden, show it
      terminal:toggle()
      if focus and terminal:win_valid() then
        terminal:focus()
        vim.cmd.startinsert()
      end
    else
      -- Terminal is already visible
      if focus then
        terminal:focus()
        vim.cmd.startinsert()
      end
    end
    return
  end

  local opts = build_opts(config, env_table, focus)
  local term_instance = Snacks.terminal.open(cmd_string, opts)
  if term_instance and term_instance:buf_valid() then
    setup_terminal_events(term_instance, config)
    patch_floating_toggle(term_instance)
    terminal = term_instance
  else
    terminal = nil
    local logger = require("claudecode.logger")
    local error_details = {}
    if not term_instance then
      table.insert(error_details, "Snacks.terminal.open() returned nil")
    elseif not term_instance:buf_valid() then
      table.insert(error_details, "terminal instance is invalid")
      if term_instance.buf and not vim.api.nvim_buf_is_valid(term_instance.buf) then
        table.insert(error_details, "buffer is invalid")
      end
      if term_instance.win and not vim.api.nvim_win_is_valid(term_instance.win) then
        table.insert(error_details, "window is invalid")
      end
    end

    local context = string.format("cmd='%s', opts=%s", cmd_string, vim.inspect(opts))
    local error_msg = string.format(
      "Failed to open Claude terminal using Snacks. Details: %s. Context: %s",
      table.concat(error_details, ", "),
      context
    )
    vim.notify(error_msg, vim.log.levels.ERROR)
    logger.debug("terminal", error_msg)
  end
end

---Close the terminal
function M.close()
  if not is_available() then
    return
  end
  if terminal and terminal:buf_valid() then
    terminal:close()
  end
end

---Simple toggle: always show/hide terminal regardless of focus
---@param cmd_string string
---@param env_table table
---@param config table
function M.simple_toggle(cmd_string, env_table, config)
  if not is_available() then
    vim.notify("Snacks.nvim terminal provider selected but Snacks.terminal not available.", vim.log.levels.ERROR)
    return
  end

  local logger = require("claudecode.logger")

  -- Check if terminal exists and is visible
  if terminal and terminal:buf_valid() and terminal:win_valid() then
    -- Terminal is visible, hide it
    logger.debug("terminal", "Simple toggle: hiding visible terminal")
    terminal:toggle()
  elseif terminal and terminal:buf_valid() and not terminal:win_valid() then
    -- Terminal exists but not visible, show it
    logger.debug("terminal", "Simple toggle: showing hidden terminal")
    terminal:toggle()
  else
    -- No terminal exists, create new one
    logger.debug("terminal", "Simple toggle: creating new terminal")
    M.open(cmd_string, env_table, config)
  end
end

---Smart focus toggle: switches to terminal if not focused, hides if currently focused
---@param cmd_string string
---@param env_table table
---@param config table
function M.focus_toggle(cmd_string, env_table, config)
  if not is_available() then
    vim.notify("Snacks.nvim terminal provider selected but Snacks.terminal not available.", vim.log.levels.ERROR)
    return
  end

  local logger = require("claudecode.logger")

  -- Terminal exists, is valid, but not visible
  if terminal and terminal:buf_valid() and not terminal:win_valid() then
    logger.debug("terminal", "Focus toggle: showing hidden terminal")
    terminal:toggle()
  -- Terminal exists, is valid, and is visible
  elseif terminal and terminal:buf_valid() and terminal:win_valid() then
    local claude_term_neovim_win_id = terminal.win
    local current_neovim_win_id = vim.api.nvim_get_current_win()

    -- you're IN it
    if claude_term_neovim_win_id == current_neovim_win_id then
      logger.debug("terminal", "Focus toggle: hiding terminal (currently focused)")
      terminal:toggle()
    -- you're NOT in it
    else
      logger.debug("terminal", "Focus toggle: focusing terminal")
      vim.api.nvim_set_current_win(claude_term_neovim_win_id)
      if terminal.buf and vim.api.nvim_buf_is_valid(terminal.buf) then
        if vim.api.nvim_buf_get_option(terminal.buf, "buftype") == "terminal" then
          vim.api.nvim_win_call(claude_term_neovim_win_id, function()
            vim.cmd("startinsert")
          end)
        end
      end
    end
  -- No terminal exists
  else
    logger.debug("terminal", "Focus toggle: creating new terminal")
    M.open(cmd_string, env_table, config)
  end
end

---Legacy toggle function for backward compatibility (defaults to simple_toggle)
---@param cmd_string string
---@param env_table table
---@param config table
function M.toggle(cmd_string, env_table, config)
  M.simple_toggle(cmd_string, env_table, config)
end

---Get the active terminal buffer number
---@return number?
function M.get_active_bufnr()
  if terminal and terminal:buf_valid() and terminal.buf then
    if vim.api.nvim_buf_is_valid(terminal.buf) then
      return terminal.buf
    end
  end
  return nil
end

---Is the terminal provider available?
---@return boolean
function M.is_available()
  return is_available()
end

---For testing purposes
---@return table? terminal The terminal instance, or nil
function M._get_terminal_for_test()
  return terminal
end

---@type ClaudeCodeTerminalProvider
return M
