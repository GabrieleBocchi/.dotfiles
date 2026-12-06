-- tmux owns the sessions, so Ghostty and Rex clients see the same ones.
-- Only Rex for iOS runs this action: Mac and Windows clients use their own config.
local DEFAULT_TMUX_SESSION = "main"

local function run_ok(argv)
  local r = rex.exec(argv, { timeout = 5 })
  return r ~= nil and r.ok, r
end

local function tmux_sessions()
  local ok, r = run_ok({ "tmux", "list-sessions", "-F", "#{session_name}" })
  local names = {}
  -- No tmux server running is a normal case: the list stays empty.
  if ok then
    for name in r.stdout:gmatch("[^\n]+") do
      names[#names + 1] = name
    end
  end
  return names
end

local function attach_command(name)
  local cmd = {}
  -- A tmux server started inside rex.service gets SIGKILL when the unit stops
  -- (KillMode=mixed). A scope of its own keeps it alive across Rex restarts.
  if run_ok({ "test", "-d", "/run/systemd/system" }) then
    cmd = { "systemd-run", "--user", "--scope", "--quiet", "--" }
  end
  -- TMUX leaks in when the server was started from a tmux pane, and blocks nesting.
  for _, word in ipairs({ "env", "-u", "TMUX", "tmux", "new-session", "-A", "-s", name }) do
    cmd[#cmd + 1] = word
  end
  return cmd
end

rex.action{
  name = "tmux",
  title = "Attach tmux Session",
  description = "Open a tab attached to a tmux session, or create one.",
  category = "tmux",
  keywords = "tmux attach session ghostty",
  run = function()
    local names = tmux_sessions()
    local name = DEFAULT_TMUX_SESSION
    if #names > 0 then
      local choice = rex.ui.pick{
        title = "tmux session",
        placeholder = "Pick a session or type a new name",
        items = names,
        allow_other = true,
      }
      if choice == nil then
        return
      end
      if type(choice) == "table" then
        name = choice.text
      else
        name = choice
      end
      name = name:match("^%s*(.-)%s*$")
      if name == "" then
        return
      end
    end

    local _, err = rex.session.new_window{
      window_label = "tmux: " .. name,
      layout = rex.layout.block{
        flavor = "com.superlogical.terminal.shell",
        options = { command = attach_command(name) },
      },
    }
    if err ~= nil then
      error(err, 0)
    end
  end,
}
