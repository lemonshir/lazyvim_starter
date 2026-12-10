local root = vim.fn.expand("~/ws/repos")
local projects = { vim.fn.expand("$HOME"), "/tmp", root }

for _, name in ipairs(vim.fn.readdir(root)) do
  local path = root .. "/" .. name
  if vim.fn.isdirectory(path) == 1 then
    projects[#projects + 1] = path
  end
end

return {
  "folke/snacks.nvim",
  opts = {
    gitbrowse = {
      url_patterns = {
        ["^https://github%-vcf%.devops%.broadcom%.net/"] = {
          branch = "/tree/{branch}",
          file = "/blob/{branch}/{file}#L{line_start}-L{line_end}",
          permalink = "/blob/{commit}/{file}#L{line_start}-L{line_end}",
          commit = "/commit/{commit}",
        },
      },
    },
    terminal = {
      win = {
        position = "float",
        width = 0, -- Snacks uses 0 for the full available width.
        height = function()
          return vim.o.lines - 1
        end,
      },
    },

    picker = {
      sources = {
        explorer = { hidden = true },
        files = { hidden = true },
        grep = { hidden = true },
        grep_word = { hidden = true },
        notifications = {
          win = {
            preview = {
              wo = {
                wrap = true,
                linebreak = true,
              },
            },
          },
        },
        projects = {
          projects = projects,
          confirm = function(picker, item)
            picker:close()
            if not item then
              return
            end

            -- Wait for picker windows to close before saving the project layout.
            vim.schedule(function()
              require("config.project_session").switch(item.file)
            end)
          end,
        },
      },
    },
  },
}
