-- Automatic extraction and forwarding of outer-chat pasted images (and optional
-- explicit image file paths) for maki-triad subagents.
--
-- Maki's Lua subagent API (`Session:prompt(text)`) accepts text only, while
-- Maki's built-in `view_image` tool is available to vision-capable `research_sub`
-- and `general_sub` subagents (and gated out automatically for text-only models).
-- This module extracts pasted `maki.image.Image` blocks from the outer session
-- into the session's plugin data dir (`<session_data_dir>/attachments/`) so
-- vision-capable Triad/Duo subagents can inspect them directly via `view_image`
-- without polluting the user's git working tree or triggering extra prompts.

local M = {}

M.MAX_SESSION_IMAGES = 8

local MEDIA_TO_EXT = {
  ["image/png"] = "png",
  ["image/jpeg"] = "jpg",
  ["image/jpg"] = "jpg",
  ["image/gif"] = "gif",
  ["image/webp"] = "webp",
}

local FORMAT_TO_MEDIA = {
  png = "image/png",
  jpeg = "image/jpeg",
  jpg = "image/jpeg",
  gif = "image/gif",
  webp = "image/webp",
}

local function warn(host, msg)
  if host and host.log and host.log.warn then
    host.log.warn("maki-triad: " .. msg)
  end
end

local function trim(s)
  if type(s) ~= "string" then
    return nil
  end
  local out = s:match("^%s*(.-)%s*$")
  return out ~= "" and out or nil
end

local function ext_for_media(media_type)
  if type(media_type) ~= "string" then
    return "png"
  end
  return MEDIA_TO_EXT[media_type:lower()] or "png"
end

local function label_for_media(media_type)
  if type(media_type) ~= "string" or media_type == "" then
    return nil
  end
  local sub = media_type:lower():match("^image/(.+)$")
  if not sub then
    return media_type:upper()
  end
  if sub == "jpeg" then
    return "JPEG"
  end
  return sub:upper()
end

local function byte_len(data)
  if type(data) == "string" then
    return #data
  end
  if type(buffer) == "table" and type(buffer.len) == "function" then
    local ok, n = pcall(buffer.len, data)
    if ok and type(n) == "number" then
      return n
    end
  end
  return 0
end

--- Decode raw bytes, media_type, and dimensions from a session image block source.
--- Supports Maki's `maki.image.Image` userdata as well as plain `{ media_type, data }` tables.
local function extract_source_bytes(host, source)
  if source == nil then
    return nil, nil, nil, nil, "missing image source"
  end

  local width, height = nil, nil
  if type(source) == "userdata" or (type(source) == "table" and type(source.width) == "function") then
    local ok_w, w = pcall(function()
      return source:width()
    end)
    local ok_h, h = pcall(function()
      return source:height()
    end)
    if ok_w and type(w) == "number" and ok_h and type(h) == "number" then
      width, height = w, h
    end
  elseif type(source) == "table" then
    if type(source.width) == "number" and type(source.height) == "number" then
      width, height = source.width, source.height
    end
  end

  local media_type, b64_data = nil, nil

  -- Fast path: plain table `{ media_type = ..., data = ... }` (or raw bytes in `bytes`).
  if type(source) == "table" then
    if type(source.bytes) == "string" and source.bytes ~= "" then
      media_type = type(source.media_type) == "string" and source.media_type or "image/png"
      return source.bytes, media_type, width, height, nil
    end
    if type(source.data) == "string" and source.data ~= "" then
      b64_data = source.data
      media_type = type(source.media_type) == "string" and source.media_type or "image/png"
    end
  end

  -- Maki's `maki.image.Image` userdata encodes via `maki.json.encode` to
  -- `{ type = "base64", media_type = "image/...", data = "<base64>" }` with zero re-encoding.
  if not b64_data and host.json and host.json.encode and host.json.decode then
    local ok_enc, encoded = pcall(host.json.encode, source)
    if ok_enc and type(encoded) == "string" then
      local ok_dec, parsed = pcall(host.json.decode, encoded)
      if ok_dec and type(parsed) == "table" and type(parsed.data) == "string" and parsed.data ~= "" then
        b64_data = parsed.data
        media_type = type(parsed.media_type) == "string" and parsed.media_type or "image/png"
      end
    end
  end

  if b64_data then
    if host.base64 and host.base64.decode then
      local ok_b64, raw, dec_err = pcall(host.base64.decode, b64_data)
      if ok_b64 and raw then
        if (not width or not height) and host.image and host.image.probe then
          local ok_p, info = pcall(host.image.probe, raw)
          if ok_p and type(info) == "table" then
            width = width or info.width
            height = height or info.height
            if not media_type and info.format then
              media_type = FORMAT_TO_MEDIA[info.format]
            end
          end
        end
        return raw, media_type or "image/png", width, height, nil
      end
      return nil, nil, nil, nil, "base64 decode failed: " .. tostring(dec_err or raw)
    end
    return nil, nil, nil, nil, "maki.base64.decode unavailable"
  end

  -- Fallback: ask `maki.image.Image` to encode directly to PNG bytes.
  if type(source) == "userdata" or (type(source) == "table" and type(source.encode) == "function") then
    local ok_png, png_bytes = pcall(function()
      return source:encode("png")
    end)
    if ok_png and png_bytes then
      return png_bytes, "image/png", width, height, nil
    end
  end

  return nil, nil, nil, nil, "unsupported image source payload"
end

--- Determine the first message index in `messages` that belongs to the current
--- workflow segment (strictly after the last *successful* prior `triad_start` call,
--- ignoring the currently executing `triad_start` turn at the end of the transcript).
function M.find_segment_start(messages)
  if type(messages) ~= "table" or #messages == 0 then
    return 1
  end

  -- Map tool_use_id -> message index of any prior `triad_start` call,
  -- and note whether its corresponding `tool_result` succeeded.
  local start_calls = {}
  local last_success_result_idx = 0

  for i, msg in ipairs(messages) do
    if type(msg) == "table" and type(msg.content) == "table" then
      if msg.role == "assistant" then
        for _, block in ipairs(msg.content) do
          if type(block) == "table" and block.type == "tool_use" and block.name == "triad_start" and block.id then
            start_calls[block.id] = i
          end
        end
      elseif msg.role == "user" then
        for _, block in ipairs(msg.content) do
          if
            type(block) == "table"
            and block.type == "tool_result"
            and block.tool_use_id
            and start_calls[block.tool_use_id]
          then
            if block.is_error ~= true then
              last_success_result_idx = i
            end
          end
        end
      end
    end
  end

  return last_success_result_idx + 1
end

local function fetch_session_messages(host, ctx)
  if not host or not host.session or not host.session.messages then
    return nil
  end
  local sid = ctx and ctx.session_id and ctx:session_id() or nil
  local opts = sid and { session = sid } or nil
  local ok, msgs, err = pcall(host.session.messages, opts)
  if not ok then
    warn(host, "failed to query outer session messages for images: " .. tostring(msgs))
    return nil
  end
  if not msgs then
    if err then
      warn(host, "could not read outer session messages for images: " .. tostring(err))
    end
    return nil
  end
  if type(msgs) ~= "table" then
    return nil
  end
  return msgs
end

local function collect_session_blocks(messages, start_idx)
  local found = {}
  if type(messages) ~= "table" then
    return found
  end
  local from = math.max(1, start_idx or 1)
  for mi = from, #messages do
    local msg = messages[mi]
    if type(msg) == "table" and msg.role == "user" and type(msg.content) == "table" then
      for bi, block in ipairs(msg.content) do
        if type(block) == "table" and block.type == "image" and block.source ~= nil then
          table.insert(found, {
            message_index = mi,
            block_index = bi,
            source = block.source,
          })
        end
      end
    end
  end

  if #found > M.MAX_SESSION_IMAGES then
    local trimmed = {}
    for i = #found - M.MAX_SESSION_IMAGES + 1, #found do
      table.insert(trimmed, found[i])
    end
    return trimmed
  end
  return found
end

local function ensure_attachments_dir(host, paths)
  if not paths or not paths.attachments_dir then
    return false, "missing attachments_dir"
  end
  local ok, mkdir_err = host.fs.mkdir(paths.attachments_dir, { parents = true })
  if ok == nil and mkdir_err then
    return false, tostring(mkdir_err)
  end
  return true, nil
end

local function write_session_images(host, paths, state, blocks)
  local added = {}
  if not blocks or #blocks == 0 then
    return added
  end

  local dir_ok, dir_err = ensure_attachments_dir(host, paths)
  if not dir_ok then
    warn(host, "could not create attachments dir: " .. tostring(dir_err))
    return added
  end

  state.images = state.images or {}
  state.next_image_seq = state.next_image_seq or (#state.images + 1)

  for _, item in ipairs(blocks) do
    local raw, media_type, width, height, ext_err = extract_source_bytes(host, item.source)
    if raw then
      local seq = state.next_image_seq
      local ext = ext_for_media(media_type)
      local filename = string.format("image-%02d.%s", seq, ext)
      local full_path = host.fs.joinpath(paths.attachments_dir, filename)
      local write_fn = host.fs.write or host.fs.atomic_write
      if write_fn then
        local wok, werr = write_fn(full_path, raw)
        if wok then
          state.next_image_seq = seq + 1
          local entry = {
            path = full_path,
            origin = "session",
            media_type = media_type,
            width = width,
            height = height,
            bytes = byte_len(raw),
            message_index = item.message_index,
            block_index = item.block_index,
          }
          table.insert(state.images, entry)
          table.insert(added, entry)
        else
          warn(host, "could not save pasted image " .. full_path .. ": " .. tostring(werr))
        end
      end
    else
      warn(
        host,
        string.format(
          "skipping unreadable pasted image at msg #%d block #%d: %s",
          item.message_index,
          item.block_index,
          tostring(ext_err)
        )
      )
    end
  end

  return added
end

local function has_image_path(images, target_path)
  if type(images) ~= "table" then
    return false
  end
  for _, img in ipairs(images) do
    if img.path == target_path then
      return true
    end
  end
  return false
end

local function resolve_explicit_path(host, raw_path)
  if host and host.fs and host.fs.abspath then
    local ok, abs = pcall(host.fs.abspath, raw_path)
    if ok and type(abs) == "string" and abs ~= "" then
      return abs
    end
  end
  if raw_path:match("^/") or raw_path:match("^~") then
    return raw_path
  end
  local cwd = host and host.uv and host.uv.cwd and host.uv.cwd() or nil
  if cwd and host.fs and host.fs.joinpath then
    return host.fs.joinpath(cwd, raw_path)
  end
  return raw_path
end

local function add_explicit_images(host, state, explicit_paths)
  local added = {}
  if type(explicit_paths) ~= "table" or #explicit_paths == 0 then
    return added, nil
  end

  state.images = state.images or {}

  for _, raw in ipairs(explicit_paths) do
    local p = trim(raw)
    if p then
      local resolved = resolve_explicit_path(host, p)
      if host.fs and host.fs.metadata then
        local meta = host.fs.metadata(resolved)
        if not meta then
          return nil, 'attached image file not found: "' .. p .. '"'
        end
        if meta.is_dir then
          return nil, 'attached image path is a directory, not an image file: "' .. p .. '"'
        end
      end

      if not has_image_path(state.images, resolved) then
        local width, height, media_type, bytes = nil, nil, nil, nil
        if host.fs and host.fs.read_bytes and host.image and host.image.probe then
          local ok_r, raw_bytes = pcall(host.fs.read_bytes, resolved)
          if ok_r and raw_bytes then
            bytes = byte_len(raw_bytes)
            local ok_p, info = pcall(host.image.probe, raw_bytes)
            if ok_p and type(info) == "table" then
              width = info.width
              height = info.height
              media_type = info.format and FORMAT_TO_MEDIA[info.format] or nil
            end
          end
        end
        local entry = {
          path = resolved,
          origin = "explicit",
          media_type = media_type,
          width = width,
          height = height,
          bytes = bytes,
        }
        table.insert(state.images, entry)
        table.insert(added, entry)
      end
    end
  end

  return added, nil
end

--- Collect initial images when `triad_start` begins:
--- 1. Any images pasted by the user in the current outer-chat workflow segment
---    (when `opts.forward_session_images ~= false`).
--- 2. Any explicit workspace/file image paths passed via `input.images`.
function M.collect_initial(host, ctx, paths, state, opts)
  opts = opts or {}
  state.images = {}
  state.next_image_seq = 1
  state.last_synced_msg_index = 0
  state.role_seen_images = { architect = 0, implementer = 0, reviewer = 0 }

  local added = {}

  if opts.forward_session_images ~= false then
    local msgs = fetch_session_messages(host, ctx)
    if msgs then
      local start_idx = M.find_segment_start(msgs)
      local blocks = collect_session_blocks(msgs, start_idx)
      local from_session = write_session_images(host, paths, state, blocks)
      for _, e in ipairs(from_session) do
        table.insert(added, e)
      end
      state.last_synced_msg_index = #msgs
    end
  end

  local from_explicit, exp_err = add_explicit_images(host, state, opts.explicit_paths)
  if exp_err then
    return nil, exp_err
  end
  for _, e in ipairs(from_explicit or {}) do
    table.insert(added, e)
  end

  return added, nil
end

--- Sync any newly pasted outer-chat images (or newly passed explicit `images`)
--- during `triad_step` so screenshots pasted at a review/refinement gate reach
--- the subagents immediately.
function M.sync_new(host, ctx, paths, state, opts)
  opts = opts or {}
  state.images = state.images or {}
  state.role_seen_images = state.role_seen_images or { architect = 0, implementer = 0, reviewer = 0 }

  local added = {}

  if opts.forward_session_images ~= false then
    local msgs = fetch_session_messages(host, ctx)
    if msgs then
      local prev = state.last_synced_msg_index or 0
      if #msgs > prev then
        local blocks = collect_session_blocks(msgs, prev + 1)
        local from_session = write_session_images(host, paths, state, blocks)
        for _, e in ipairs(from_session) do
          table.insert(added, e)
        end
        state.last_synced_msg_index = #msgs
      end
    end
  end

  local from_explicit, exp_err = add_explicit_images(host, state, opts.explicit_paths)
  if exp_err then
    return nil, exp_err
  end
  for _, e in ipairs(from_explicit or {}) do
    table.insert(added, e)
  end

  return added, nil
end

--- Return the images a given subagent role has not yet inspected.
--- Fresh sessions receive all attached images; resumed sessions receive only
--- images added since that role last ran with vision enabled.
function M.pending_for_role(state, role, resumed)
  local all = state and state.images
  if type(all) ~= "table" or #all == 0 then
    return {}, false
  end
  if not resumed then
    return all, false
  end
  local seen = (state.role_seen_images and state.role_seen_images[role]) or 0
  if seen >= #all then
    return {}, false
  end
  local slice = {}
  for i = seen + 1, #all do
    table.insert(slice, all[i])
  end
  return slice, seen > 0
end

--- Mark all currently attached images as seen by `role` if the model had vision enabled.
function M.mark_seen(state, role, supports_vision)
  if not state or not role or not supports_vision then
    return
  end
  state.role_seen_images = state.role_seen_images or { architect = 0, implementer = 0, reviewer = 0 }
  state.role_seen_images[role] = type(state.images) == "table" and #state.images or 0
end

local function format_entry_meta(img)
  local parts = {}
  if img.origin == "session" then
    table.insert(parts, "pasted in chat")
  else
    table.insert(parts, "attached file")
  end
  local fmt = label_for_media(img.media_type)
  if fmt then
    table.insert(parts, fmt)
  end
  if img.width and img.height then
    table.insert(parts, string.format("%dx%d", img.width, img.height))
  end
  return table.concat(parts, ", ")
end

--- Render a prompt section describing attached images for a subagent.
--- Returns `nil` when there are no pending images for this turn.
function M.format_prompt_section(images, opts)
  if type(images) ~= "table" or #images == 0 then
    return nil
  end
  opts = opts or {}

  local lines = {}
  if opts.supports_vision then
    if opts.is_update then
      table.insert(lines, "## Newly Attached Images (Inspect with `view_image`)")
      table.insert(
        lines,
        "The user attached new image(s) since your previous turn. Call the `view_image` tool on each path below before continuing so you inspect the actual visual details directly:"
      )
    else
      table.insert(lines, "## Attached Images (Inspect with `view_image`)")
      table.insert(
        lines,
        "The user attached the following image(s) to this request. Call the `view_image` tool on each path below before finalizing your analysis, edits, or review so you inspect the actual visual details directly rather than relying only on text descriptions:"
      )
    end
    for _, img in ipairs(images) do
      table.insert(lines, string.format("- `%s` (%s)", img.path, format_entry_meta(img)))
    end
  else
    table.insert(lines, "## Attached Images (Not Directly Viewable by This Model)")
    table.insert(
      lines,
      string.format(
        "The user attached %d image(s) to this request, but your configured model does not have vision input enabled in Maki (`view_image` is unavailable). Rely on the written visual description in the task/outline above and inspect the codebase directly.",
        #images
      )
    )
  end

  return table.concat(lines, "\n")
end

return M
