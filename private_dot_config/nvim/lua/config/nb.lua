local M = {}

-- NB_EDITOR=: / NO_COLOR=1 … nb の対話・色出力を抑止
-- GIT_TERMINAL_PROMPT=0 / ssh BatchMode … auto_sync の git push が
--   認証プロンプトで固まらないようにする（ネット断時は ~5s で失敗し、
--   ノートはローカルに commit 済み。後で `nb sync` で解消できる）
local NB_CMD = table.concat({
  "NB_EDITOR=:",
  "NO_COLOR=1",
  "GIT_TERMINAL_PROMPT=0",
  "GIT_SSH_COMMAND='ssh -oBatchMode=yes -oConnectTimeout=5'",
  "nb",
}, " ")

-- add / grep / list / picker が対象にする「現在 use 中の notebook」のパス
function M.get_nb_dir()
  local output = M.run_cmd("notebooks current --path")
  if output and output[1] and vim.trim(output[1]) ~= "" then
    return vim.trim(output[1])
  end
  return vim.fn.expand("~/src/github.com/drasewkit/nb/home")
end

-- bufferline のノート判定用「全 notebook のルート」($NB_DIR)
function M.get_nb_root()
  return vim.fn.expand("~/src/github.com/drasewkit/nb")
end

function M.run_cmd(args)
  local cmd = NB_CMD .. " " .. args
  local output = vim.fn.systemlist(cmd)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return output
end

-- `nb list` の 1 行を解釈する。id はフォルダ内だと `notes/2` の形。
-- フォルダの行は `[2] 📂 notes`、画像は `[3] 🌄 foo.png`。
function M.parse_list_item(line)
  local note_id, rest = line:match("^%[(.-)%]%s*(.+)$")
  if not note_id then
    return nil
  end

  local is_folder = rest:match("^📂") ~= nil
  local is_image = rest:match("^🌄") ~= nil
  local name = rest:gsub("^📂%s*", ""):gsub("^🌄%s*", "")
  name = vim.trim(name)
  if name == "" then
    return nil
  end

  return {
    note_id = note_id,
    name = name,
    -- note_id からフォルダ部分を取り出す（直下なら ""）
    folder = note_id:match("^(.*)/[^/]+$") or "",
    is_folder = is_folder,
    is_image = is_image,
    text = line,
  }
end

-- `<フォルダ>/` の形の nb 引数（直下なら空文字）
local function folder_arg(folder)
  if not folder or folder == "" then
    return ""
  end
  return " " .. vim.fn.shellescape(folder .. "/")
end

-- id -> 絶対パス の対応表を 1 コマンドで取得（プレビューの都度 `nb show` を
-- 叩かずに済ませるため）。`nb list --paths` は `[id] /abs/path.md` 形式で、
-- フォルダの行だけ `[id] 📂 /abs/dir` になるので絶対パスの部分だけ取る。
function M.list_paths(folder)
  local output = M.run_cmd("list --paths --no-color" .. folder_arg(folder))
  if not output then
    return {}
  end
  local map = {}
  for _, line in ipairs(output) do
    local id, rest = line:match("^%[(.-)%]%s+(.+)$")
    local path = rest and rest:match("(/.+)$")
    if id and path then
      map[id] = vim.trim(path)
    end
  end
  return map
end

-- ノートの一覧。フォルダは中身を再帰的に展開して平らに並べる
-- （`nb list` は直下しか出さないため、フォルダごとに 2 回 nb を呼ぶ）。
function M.list_items(folder)
  local output = M.run_cmd("list --no-color" .. folder_arg(folder))
  if not output then
    return nil
  end

  local paths = M.list_paths(folder)
  local items = {}
  for _, line in ipairs(output) do
    local item = M.parse_list_item(line)
    if item then
      if item.is_folder then
        local sub = (item.folder ~= "" and (item.folder .. "/") or "")
                    .. item.name
        for _, child in ipairs(M.list_items(sub) or {}) do
          table.insert(items, child)
        end
      else
        item.file = paths[item.note_id]
        table.insert(items, item)
      end
    end
  end
  return items
end

-- フォルダの一覧（`notes`, `notes/sub` のような相対パス）。
-- <leader>na / ノート移動の入力補完用。nb を呼ばずにディレクトリを走査する。
function M.list_folders()
  local root = M.get_nb_dir()
  local folders = {}
  local function walk(dir, prefix)
    for name, kind in vim.fs.dir(dir) do
      if kind == "directory" and not name:match("^%.") then
        local rel = prefix .. name
        table.insert(folders, rel)
        walk(dir .. "/" .. name, rel .. "/")
      end
    end
  end
  walk(root, "")
  table.sort(folders)
  return folders
end

-- vim.ui.input の completion 用（`customlist,v:lua.require'config.nb'.complete_folder`）
function M.complete_folder(arg_lead)
  local result = {}
  for _, f in ipairs(M.list_folders()) do
    if vim.startswith(f, arg_lead) then
      table.insert(result, f .. "/")
    end
  end
  return result
end

function M.get_title(filepath)
  local nb_root = M.get_nb_root()
  if not vim.startswith(filepath, nb_root) then
    return nil
  end

  local file = io.open(filepath, "r")
  if not file then
    return nil
  end

  local first_line = file:read("*l")
  file:close()

  if first_line then
    return first_line:match("^#%s+(.+)")
  end
  return nil
end

function M.get_note_path(note_id)
  local output = M.run_cmd("show --path " .. vim.fn.shellescape(note_id))
  if output and output[1] then
    return vim.trim(output[1])
  end
  return ""
end

function M.delete_note(note_id)
  local output = M.run_cmd("delete --force " .. vim.fn.shellescape(note_id))
  return output ~= nil
end

-- title に `フォルダ/タイトル` と書くとそのフォルダに作る（なければ nb が作る）。
-- `フォルダ/` だけならタイトルはタイムスタンプ。戻り値の id は `フォルダ/3` の形。
function M.add_note(title)
  local timestamp = os.date("%Y%m%d%H%M%S")
  title = title and vim.trim(title) or ""
  local folder = ""
  local slash = title:match("^.*()/")
  if slash then
    folder = vim.trim(title:sub(1, slash - 1)):gsub("^/+", "")
    title = vim.trim(title:sub(slash + 1))
  end
  local note_title = title ~= "" and title or os.date("%Y-%m-%d %H:%M:%S")
  local args = string.format("add --no-color --filename %s --title %s",
                             vim.fn.shellescape(timestamp .. ".md"),
                             vim.fn.shellescape(note_title))
  if folder ~= "" then
    args = args .. " --folder " .. vim.fn.shellescape(folder)
  end

  local output = M.run_cmd(args)
  if not output then
    return nil
  end

  for _, line in ipairs(output) do
    local note_id = line:match("^Added: %[(.-)%]")
    if note_id then
      return note_id
    end
  end
  return nil
end

-- ノートを別のフォルダへ移す。folder が空ならノートブック直下へ。
function M.move_note(note_id, folder)
  folder = vim.trim(folder or ""):gsub("^/+", ""):gsub("/+$", "")
  local dest
  if folder == "" then
    local path = M.get_note_path(note_id)
    local nb_name = (M.run_cmd("notebooks current") or {})[1]
    if path == "" or not nb_name then
      return false
    end
    dest = vim.trim(nb_name) .. ":" .. vim.fn.fnamemodify(path, ":t")
  else
    dest = folder .. "/"
  end
  local output = M.run_cmd(string.format("move --force %s %s",
                                         vim.fn.shellescape(note_id),
                                         vim.fn.shellescape(dest)))
  return output ~= nil
end

function M.import_image(image_path, new_filename)
  if not image_path or image_path == "" then
    return nil, "No path provided"
  end

  local cleaned_path = image_path:gsub("^%s*['\"]?", "")
                                  :gsub("['\"]?%s*$", "")
  local expanded_path = vim.fn.expand(cleaned_path)

  if vim.fn.filereadable(expanded_path) == 0 then
    return nil, "File not found: " .. expanded_path
  end

  local final_filename
  if new_filename and new_filename ~= "" then
    if not new_filename:match("%.%w+$") then
      local ext = vim.fn.fnamemodify(expanded_path, ":e")
      new_filename = new_filename .. "." .. ext
    end
    final_filename = new_filename
  else
    final_filename = vim.fn.fnamemodify(expanded_path, ":t")
  end

  local escaped_path = vim.fn.shellescape(expanded_path)
  local args = "import --no-color " .. escaped_path
  if new_filename and new_filename ~= "" then
    args = args .. " " .. vim.fn.shellescape(new_filename)
  end

  local output = M.run_cmd(args)
  if not output then
    return nil, "Import failed"
  end

  for _, line in ipairs(output) do
    local note_id = line:match("%[(%d+)%]")
    if note_id then
      return note_id, final_filename
    end
  end
  return nil, "Could not parse import result"
end

return M
