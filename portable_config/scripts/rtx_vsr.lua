--[[
  @name NVIDIA RTX Video Super Resolution (VSR)
  @description Dynamically manages native D3D11 NVIDIA RTX Video Super Resolution (@rtx_vsr:d3d11vpp=scaling-mode=nvidia)
               with persistent state storage across stream restarts (~~/rtx_vsr_state.txt), clean OSD toggles,
               GPU API & Dolby Vision compatibility guards, and automatic video-drop self-healing recovery.
  @version 1.5
  @author Stremio-Kai
--]]
-- luacheck: read globals mp

local mp = require("mp")

local FILTER_LABEL = "rtx_vsr"

local state = {
    user_enabled = false,
    manual_override = false,
    force_over_anime4k = false,
    active = false,
    vsr_applied_this_file = false,
    bypassed_for_file = false,
    recovery_attempts = 0,
    current_scale_str = nil,
    last_reason = "Initializing",
    internal_vf_op = false,
    internal_shader_op = false,
    profile_resetting = false,
    last_shader_had_anime4k = false,
}

local function log(msg)
    mp.msg.info("[rtx-vsr] " .. msg)
end

local function log_warn(msg)
    mp.msg.warn("[rtx-vsr] " .. msg)
end

local function log_verbose(msg)
    mp.msg.verbose("[rtx-vsr] " .. msg)
end

-- Check if running in a headless / thumbnailer / encoding worker mpv instance
local function is_worker_instance()
    local vo = mp.get_property("vo") or ""
    local ovc = mp.get_property("ovc") or ""
    if vo == "null" or vo == "image" or ovc ~= "" then
        return true
    end
    return false
end

-- Check if headless or explicitly audio-only (never treat a post-VSR video drop as headless!)
local function is_headless()
    if is_worker_instance() then
        return true
    end
    if not state.vsr_applied_this_file then
        local vid = mp.get_property("vid") or ""
        local video = mp.get_property("video") or ""
        if vid == "no" or video == "no" then
            return true
        end
    end
    return false
end

-- Check whether an actual media file is currently loaded (never attach d3d11vpp while idle)
local function is_playback_active()
    if mp.get_property_bool("idle-active") then
        return false
    end
    local path = mp.get_property("path")
    if not path or path == "" then
        return false
    end
    return true
end

-- Check whether current GPU API supports d3d11vpp (must not be Vulkan or OpenGL)
local function is_gpu_api_d3d11_compatible()
    local api = (mp.get_property("gpu-api") or "auto"):lower()
    if api == "vulkan" or api == "opengl" then
        return false, api
    end
    return true, api
end

-- Resolve persistent state file path (~~/rtx_vsr_state.txt)
local state_file_path = nil
local function get_state_file_path()
    if not state_file_path then
        state_file_path = mp.command_native({"expand-path", "~~/rtx_vsr_state.txt"})
    end
    return state_file_path
end

-- Read persisted state from disk ("1" = enabled, "0"/missing = disabled)
local function read_persisted_state()
    if is_headless() then return false end
    local path = get_state_file_path()
    if not path or path == "" then return false end
    local f = io.open(path, "r")
    if not f then return false end
    local content = f:read("*a")
    f:close()
    if not content then return false end
    content = content:gsub("%s+", "")
    return content == "1"
end

-- Write persisted state to disk
local function write_persisted_state(enabled)
    if is_headless() then return end
    local path = get_state_file_path()
    if not path or path == "" then return end
    local f, err = io.open(path, "w")
    if f then
        f:write(enabled and "1" or "0")
        f:close()
        log_verbose("Persisted state written: " .. (enabled and "1" or "0") .. " to " .. path)
    else
        log_warn("Failed to write state file: " .. tostring(err))
    end
end

-- Show clean OSD notification without dumping raw filter chains
local function show_osd_status(enabled)
    local msg = enabled and "RTX VSR Enabled" or "RTX VSR Disabled"
    mp.osd_message(msg, 2)
end

-- Keep osd-playing-msg badge synchronized on manual toggles
local function sync_playing_msg_badge(enabled)
    local cur = mp.get_property("osd-playing-msg")
    if not cur or cur == "" then return end
    if enabled then
        if not cur:find("RTX VSR", 1, true) then
            local updated = cur:gsub(" •$", " • RTX VSR •")
            mp.set_property("osd-playing-msg", updated)
        end
    else
        if cur:find("RTX VSR", 1, true) then
            local updated = cur:gsub(" • RTX VSR", "")
            mp.set_property("osd-playing-msg", updated)
        end
    end
end

-- Format scale ratio cleanly (e.g., 2.0, 1.3333, 1.5)
local function format_scale_ratio(ratio)
    local rounded_int = math.floor(ratio + 0.5)
    if math.abs(ratio - rounded_int) < 0.0001 then
        return string.format("%.1f", rounded_int)
    end
    local s = string.format("%.4f", ratio)
    s = s:gsub("(%..-)0+$", "%1")
    s = s:gsub("%.$", ".0")
    return s
end

-- Inspect active GLSL shaders for Anime4K upscalers
local function has_anime4k_upscaler()
    local shaders = mp.get_property_native("glsl-shaders") or {}
    for _, shader in ipairs(shaders) do
        local s = tostring(shader):lower()
        if s:find("anime4k_upscale", 1, true) or s:find("anime4k_autodownscalepre", 1, true) or s:find("anime4k_restore", 1, true) then
            return true
        end
    end
    return false
end

-- Remove Anime4K shaders when user explicitly forces RTX VSR on over Anime4K
local function clear_anime4k_shaders()
    local shaders = mp.get_property_native("glsl-shaders") or {}
    if #shaders == 0 then return false end

    local filtered = {}
    local removed = false
    for _, shader in ipairs(shaders) do
        if tostring(shader):lower():find("anime4k", 1, true) then
            removed = true
        else
            table.insert(filtered, shader)
        end
    end

    if removed then
        state.internal_shader_op = true
        mp.set_property_native("glsl-shaders", filtered)
        state.internal_shader_op = false
        log("Cleared active Anime4K shaders due to manual RTX VSR override")
    end
    return removed
end

-- Detect Dolby Vision Profile 5 / IPTPQc2 streams where d3d11vpp breaks colorspace/RPU handling
local function is_dolby_vision_stream()
    local vp = mp.get_property_native("video-params") or mp.get_property_native("video-dec-params")
    if vp and vp.colormatrix == "dolbyvision" then
        return true
    end
    return false
end

-- Find the primary non-image video track in track-list
local function find_primary_video_track()
    local tracks = mp.get_property_native("track-list") or {}
    local fallback = nil
    for _, t in ipairs(tracks) do
        if t.type == "video" and not t.albumart and not t.image then
            if t.default then
                return t.id
            end
            if not fallback then
                fallback = t.id
            end
        end
    end
    return fallback
end

-- Query monitor display dimensions with fallback to OSD bounds and Win32 GetSystemMetrics
local function get_display_bounds()
    local dw = mp.get_property_number("display-width")
    local dh = mp.get_property_number("display-height")

    if not dw or not dh or dw <= 0 or dh <= 0 then
        local osd = mp.get_property_native("osd-dimensions")
        if osd and osd.w and osd.h and osd.w > 0 and osd.h > 0 then
            dw = osd.w
            dh = osd.h
        else
            dw = mp.get_property_number("osd-width")
            dh = mp.get_property_number("osd-height")
        end
    end

    if not dw or not dh or dw <= 0 or dh <= 0 then
        pcall(function()
            local ffi = require("ffi")
            ffi.cdef[[ int __stdcall GetSystemMetrics(int nIndex); ]]
            local user32 = ffi.load("user32")
            local sm_w = user32.GetSystemMetrics(0)
            local sm_h = user32.GetSystemMetrics(1)
            if sm_w > 0 and sm_h > 0 then
                dw = sm_w
                dh = sm_h
            end
        end)
    end

    if dw and dh and dw > 0 and dh > 0 then
        return dw, dh
    end
    return nil, nil
end

-- Query pre-filter source video dimensions and display-aspect-corrected dimensions
local function get_video_bounds()
    local params = mp.get_property_native("video-dec-params")
    if not params or not params.w or not params.h or params.w <= 0 or params.h <= 0 then
        params = mp.get_property_native("video-params")
    end
    if not params or not params.w or not params.h or params.w <= 0 or params.h <= 0 then
        return nil
    end

    local w = params.w
    local h = params.h
    local dw = params.dw or w
    local dh = params.dh or h

    -- Handle rotated video metadata (90/270 deg)
    local rotate = params.rotate or 0
    if rotate % 180 == 90 then
        w, h = h, w
        dw, dh = dh, dw
    end

    return {
        w = w,
        h = h,
        dw = dw,
        dh = dh,
    }
end

-- Compute VSR scale ratio while handling letterboxed / wide aspect ratios without stretching
local function calculate_vsr_scale(video, disp_w, disp_h, allow_manual_fallback)
    if mp.get_property_bool("keepaspect") == false then
        mp.set_property_bool("keepaspect", true)
    end

    local vw = video.w
    local vh = video.h
    local dar_w = video.dw
    local dar_h = video.dh

    -- Bypass if video height or display-aspect width matches or exceeds monitor bounds
    if vh >= disp_h or vw >= disp_w or dar_h >= disp_h or dar_w >= disp_w then
        if allow_manual_fallback and vh < 2160 then
            local manual_ratio = (vh <= 1080) and (1440 / vh) or 1.5
            local even_h = math.floor((vh * manual_ratio) / 2) * 2
            manual_ratio = even_h / vh
            return manual_ratio, string.format("%dx%d → %dx%d (Manual)", vw, vh, math.floor(vw * manual_ratio + 0.5), even_h)
        end
        return nil, string.format("Native/Above-Native (%dx%d on %dx%d)", vw, vh, disp_w, disp_h)
    end

    local disp_ar = disp_w / disp_h
    local video_ar = dar_w / dar_h

    -- Determine effective full-frame vertical height to prevent over-scaling letterboxed content
    local effective_h = vh
    if video_ar > (disp_ar + 0.01) then
        effective_h = dar_w / disp_ar
    end

    if effective_h >= disp_h then
        if allow_manual_fallback and vh < 2160 then
            local manual_ratio = 1.5
            local even_h = math.floor((vh * manual_ratio) / 2) * 2
            manual_ratio = even_h / vh
            return manual_ratio, string.format("%dx%d → %dx%d (Manual)", vw, vh, math.floor(vw * manual_ratio + 0.5), even_h)
        end
        return nil, string.format("Native Widescreen (%dx%d on %dx%d)", vw, vh, disp_w, disp_h)
    end

    local raw_ratio = disp_h / effective_h
    if raw_ratio <= 1.01 then
        return nil, string.format("Scale ~1.0x (%dx%d on %dx%d)", vw, vh, disp_w, disp_h)
    end

    -- Align target output height to even pixels (NV12 4:2:0 requirement in d3d11vpp)
    local scaled_h_round = math.floor(vh * raw_ratio + 0.5)
    local scaled_w_round = math.floor(vw * raw_ratio + 0.5)
    local final_ratio = raw_ratio

    if (scaled_h_round % 2 ~= 0) or (scaled_w_round % 2 ~= 0) then
        local even_h = math.floor((vh * raw_ratio) / 2) * 2
        if even_h > vh then
            final_ratio = even_h / vh
        end
    end

    return final_ratio, string.format("%dx%d → %dx%d", vw, vh, math.floor(vw * final_ratio + 0.5), math.floor(vh * final_ratio + 0.5))
end

-- Inspect current VF chain for @rtx_vsr and active CPU software filters (SVP/VapourSynth, enabled lavfi)
local function inspect_vf_chain()
    local vf_list = mp.get_property_native("vf") or {}
    local vsr_index = nil
    local vsr_entry = nil
    local has_cpu_filter = false
    local last_cpu_index = 0

    for i, filter in ipairs(vf_list) do
        local label = filter.label or ""
        local name = filter.name or ""
        if label == FILTER_LABEL then
            vsr_index = i
            vsr_entry = filter
        elseif filter.enabled ~= false then
            local lname = name:lower()
            local llabel = label:lower()
            if lname == "vapoursynth" or lname == "lavfi" or llabel:find("svp", 1, true) or llabel:find("hqdn3d", 1, true) or llabel:find("bwdif", 1, true) then
                has_cpu_filter = true
                last_cpu_index = i
            end
        end
    end

    return vf_list, vsr_index, vsr_entry, has_cpu_filter, last_cpu_index
end

-- Ensure hwdec mode matches filter graph needs:
-- - Zero-copy "d3d11va" when no enabled CPU software filters are in VF
-- - Copy-back "d3d11va-copy" when SVP/lavfi CPU filters are enabled
local function sync_hwdec_for_vf(has_cpu_filter)
    local current_hwdec = mp.get_property("hwdec") or ""
    if has_cpu_filter then
        if current_hwdec == "d3d11va" or current_hwdec == "auto" or current_hwdec == "auto-safe" then
            mp.set_property("hwdec", "d3d11va-copy")
            log("Enabled CPU filter (SVP/lavfi) detected in VF chain; switched hwdec to d3d11va-copy")
        end
    else
        if current_hwdec == "d3d11va-copy" or current_hwdec == "auto" or current_hwdec == "auto-safe" then
            mp.set_property("hwdec", "d3d11va")
            log("No enabled CPU filters in VF chain; enforced zero-copy hwdec=d3d11va")
        end
    end
end

-- Remove @rtx_vsr from the VF chain if present
local function remove_vsr_filter(reason)
    if is_worker_instance() then return end
    local _, vsr_index = inspect_vf_chain()
    if vsr_index then
        state.internal_vf_op = true
        mp.commandv("vf", "remove", "@" .. FILTER_LABEL)
        state.internal_vf_op = false
        log("Removed @rtx_vsr filter (" .. (reason or "bypassed") .. ")")
    end
    state.active = false
    state.current_scale_str = nil
    state.last_reason = reason or "Bypassed"
    mp.set_property_bool("user-data/rtx-vsr-active", false)
end

-- Self-healing recovery: if d3d11vpp creation fails and MPV deselects the video track (audio-only black screen),
-- immediately strip @rtx_vsr and re-select the primary video track so video recovers automatically.
local function recover_dropped_video_track(trigger_reason)
    if is_worker_instance() or not is_playback_active() then return end
    if state.recovery_attempts >= 2 then return end

    local vid = mp.get_property_native("vid")
    if vid ~= false and vid ~= "no" and vid ~= nil then
        return
    end

    local primary_vid = find_primary_video_track()
    if not primary_vid then
        return
    end

    state.recovery_attempts = state.recovery_attempts + 1
    state.bypassed_for_file = true
    remove_vsr_filter("Auto-recovery after video track drop (" .. tostring(trigger_reason) .. ")")
    mp.set_property_number("vid", primary_vid)
    log_warn(string.format("Recovered dropped video track (vid=%d) after @rtx_vsr failure (%s)", primary_vid, tostring(trigger_reason)))
end

-- Engage @rtx_vsr in the VF chain at the tail (after CPU filters) without duplication
local function engage_vsr_filter(scale_str)
    if is_headless() or not is_playback_active() then return end

    -- Strict D3D11 guard: never attach d3d11vpp on Vulkan/OpenGL contexts (causes fatal Video: no video)
    local api_ok, api_name = is_gpu_api_d3d11_compatible()
    if not api_ok then
        remove_vsr_filter("Incompatible gpu-api=" .. api_name)
        log_warn("Refusing to attach d3d11vpp on non-D3D11 gpu-api=" .. api_name)
        return
    end

    local filter_spec = (scale_str and scale_str ~= "")
        and string.format("@%s:d3d11vpp=scaling-mode=nvidia:scale=%s", FILTER_LABEL, scale_str)
        or string.format("@%s:d3d11vpp=scaling-mode=nvidia", FILTER_LABEL)

    local vf_list, vsr_index, vsr_entry, has_cpu_filter, last_cpu_index = inspect_vf_chain()
    sync_hwdec_for_vf(has_cpu_filter)

    local needs_reorder = vsr_index and has_cpu_filter and (vsr_index < last_cpu_index)
    local current_scale = vsr_entry and vsr_entry.params and vsr_entry.params.scale

    if vsr_index and not needs_reorder and current_scale == scale_str and vsr_entry.enabled ~= false then
        state.active = true
        state.vsr_applied_this_file = true
        state.current_scale_str = scale_str
        mp.set_property_bool("user-data/rtx-vsr-active", true)
        return
    end

    state.internal_vf_op = true
    if needs_reorder then
        local reordered = {}
        for i, f in ipairs(vf_list) do
            if f.label ~= FILTER_LABEL then
                if vsr_index and i > vsr_index and f.enabled == false and f.label ~= "blackdetect" then
                    f.enabled = true
                end
                table.insert(reordered, f)
            end
        end
        mp.set_property_native("vf", reordered)
        mp.commandv("vf", "append", filter_spec)
    else
        if vsr_index then
            mp.commandv("vf", "remove", "@" .. FILTER_LABEL)
        end
        mp.commandv("vf", "append", filter_spec)
    end
    state.internal_vf_op = false

    state.active = true
    state.vsr_applied_this_file = true
    state.current_scale_str = scale_str
    mp.set_property_bool("user-data/rtx-vsr-active", true)
    log(string.format("Engaged %s [Quality: Driver-Managed]", filter_spec))
end

-- Core evaluation loop
local function evaluate_vsr(user_interactive)
    if state.internal_vf_op or state.profile_resetting or is_headless() then return end

    -- Never attach or evaluate filters when idle (prevents stale d3d11vpp across stream opens)
    if not is_playback_active() then
        remove_vsr_filter("Idle")
        return
    end

    -- 1. Check user toggle state and per-file safety bypass
    if not state.user_enabled then
        remove_vsr_filter("Disabled by persisted state")
        return
    end

    if state.bypassed_for_file and not user_interactive then
        remove_vsr_filter("Bypassed for current file after recovery")
        return
    end

    -- 2. Check GPU API compatibility (never attach d3d11vpp on Vulkan/OpenGL)
    local api_ok, api_name = is_gpu_api_d3d11_compatible()
    if not api_ok then
        remove_vsr_filter("Incompatible gpu-api=" .. api_name)
        return
    end

    -- 3. Protect Dolby Vision Profile 5 streams (d3d11vpp does not preserve DV IPTPQc2/RPU)
    if is_dolby_vision_stream() then
        remove_vsr_filter("Bypassed for Dolby Vision stream")
        return
    end

    -- 4. Check Anime4K shader compatibility
    if has_anime4k_upscaler() and not state.force_over_anime4k then
        remove_vsr_filter("Yielding to active Anime4K shaders")
        return
    end

    -- 5. Check video parameters and display bounds
    local video = get_video_bounds()
    local disp_w, disp_h = get_display_bounds()
    if not video or not disp_w or not disp_h then
        -- Only attach baseline filter if a video track is actually selected
        local vid = mp.get_property_native("vid")
        if vid and vid ~= false and vid ~= "no" then
            engage_vsr_filter(nil)
            log_verbose("Attached baseline filter while waiting for video/display bounds")
        end
        return
    end

    -- 6. Calculate vertical scale ratio (with letterbox protection)
    local ratio, desc = calculate_vsr_scale(video, disp_w, disp_h, state.manual_override)
    if not ratio then
        remove_vsr_filter(desc)
        return
    end

    local scale_str = format_scale_ratio(ratio)
    state.last_reason = desc
    engage_vsr_filter(scale_str)
end

-- Toggle handler for script-binding / script-message (Shift+R)
local function toggle_vsr()
    if is_headless() then return end

    if state.user_enabled and state.active then
        -- Toggle OFF
        state.user_enabled = false
        state.manual_override = false
        state.force_over_anime4k = false
        write_persisted_state(false)
        remove_vsr_filter("Toggled off by user")
        mp.set_property_bool("user-data/rtx-vsr-active", false)
        mp.set_property_bool("user-data/rtx-vsr-persisted-enabled", false)
        sync_playing_msg_badge(false)
        show_osd_status(false)
        log("RTX VSR toggled OFF by user (state saved: 0)")
    else
        -- Toggle ON
        state.user_enabled = true
        state.manual_override = true
        state.bypassed_for_file = false
        state.recovery_attempts = 0
        write_persisted_state(true)
        mp.set_property_bool("user-data/rtx-vsr-persisted-enabled", true)

        -- Ensure GPU API is D3D11 BEFORE attaching d3d11vpp
        local api_ok, api_name = is_gpu_api_d3d11_compatible()
        if not api_ok then
            log("Switching gpu-api from " .. api_name .. " to d3d11 before engaging RTX VSR")
            mp.set_property("gpu-api", "d3d11")
        end

        if has_anime4k_upscaler() then
            state.force_over_anime4k = true
            clear_anime4k_shaders()
        end

        if is_playback_active() then
            evaluate_vsr(true)
            if not state.active and not is_dolby_vision_stream() then
                engage_vsr_filter(nil)
            end
        end

        sync_playing_msg_badge(true)
        show_osd_status(true)
        log("RTX VSR toggled ON by user (state saved: 1)")
    end
end

-- Observers for video parameters, display bounds, VF chain, GLSL shaders, GPU API, and video track health
mp.observe_property("video-params", "native", function()
    evaluate_vsr(false)
end)

mp.observe_property("video-dec-params", "native", function()
    evaluate_vsr(false)
end)

mp.observe_property("display-height", "number", function()
    evaluate_vsr(false)
end)

mp.observe_property("display-width", "number", function()
    evaluate_vsr(false)
end)

mp.observe_property("gpu-api", "string", function(_, api)
    if is_worker_instance() then return end
    local api_lower = (api or "auto"):lower()
    if api_lower == "vulkan" or api_lower == "opengl" then
        local _, vsr_index = inspect_vf_chain()
        if vsr_index or state.active then
            log_warn("Detected switch to non-D3D11 gpu-api=" .. api_lower .. "; stripping @rtx_vsr to prevent video drop")
            state.bypassed_for_file = true
            remove_vsr_filter("Non-D3D11 gpu-api=" .. api_lower)
        end
        -- Schedule self-healing check in case the synchronous VO reinit already dropped vid
        mp.add_timeout(0.25, function()
            recover_dropped_video_track("gpu-api=" .. api_lower)
        end)
    elseif api_lower == "d3d11" and state.user_enabled and not state.bypassed_for_file and is_playback_active() then
        evaluate_vsr(false)
    end
end)

mp.observe_property("vid", "native", function(_, vid_val)
    if is_worker_instance() or not is_playback_active() then return end
    if (vid_val == false or vid_val == "no") and (state.vsr_applied_this_file or state.active) then
        mp.add_timeout(0.15, function()
            recover_dropped_video_track("vid-deselected")
        end)
    end
end)

mp.observe_property("vf", "native", function()
    if state.internal_vf_op or state.profile_resetting or is_headless() or not is_playback_active() then return end

    local _, vsr_index, vsr_entry = inspect_vf_chain()
    local vsr_present = (vsr_index ~= nil) and (vsr_entry.enabled ~= false)

    -- Detect direct external toggle (e.g. from external commands)
    if state.active and not vsr_present then
        state.user_enabled = false
        state.manual_override = false
        state.force_over_anime4k = false
        state.active = false
        state.current_scale_str = nil
        state.last_reason = "Disabled externally"
        write_persisted_state(false)
        mp.set_property_bool("user-data/rtx-vsr-active", false)
        mp.set_property_bool("user-data/rtx-vsr-persisted-enabled", false)
        show_osd_status(false)
        log("Disabled @rtx_vsr via external toggle (state saved: 0)")
        return
    elseif vsr_present and (not state.user_enabled or not state.active) then
        state.user_enabled = true
        state.manual_override = true
        state.bypassed_for_file = false
        write_persisted_state(true)
        mp.set_property_bool("user-data/rtx-vsr-persisted-enabled", true)
        if has_anime4k_upscaler() then
            state.force_over_anime4k = true
            clear_anime4k_shaders()
        end
        evaluate_vsr(false)
        show_osd_status(true)
        log("Enabled @rtx_vsr via external toggle (state saved: 1)")
        return
    end

    evaluate_vsr(false)
end)

mp.observe_property("glsl-shaders", "native", function()
    if state.internal_shader_op or state.profile_resetting or is_headless() or not is_playback_active() then return end
    local has_a4k = has_anime4k_upscaler()
    if has_a4k and not state.last_shader_had_anime4k then
        state.force_over_anime4k = false
        state.manual_override = false
    end
    state.last_shader_had_anime4k = has_a4k
    evaluate_vsr(false)
end)

-- Stream Initialization: read persisted state and prepare GPU API cleanly before decode
local function on_start_file()
    if is_headless() then return end
    local enabled = read_persisted_state()
    state.user_enabled = enabled
    state.active = false
    state.vsr_applied_this_file = false
    state.bypassed_for_file = false
    state.recovery_attempts = 0
    state.current_scale_str = nil
    state.manual_override = false
    state.force_over_anime4k = false
    state.profile_resetting = false
    state.last_reason = "Loading"
    mp.set_property_bool("user-data/rtx-vsr-persisted-enabled", enabled)
    mp.set_property_bool("user-data/rtx-vsr-active", false)

    -- Ensure D3D11 is set before decoder/VO init if RTX VSR is enabled; otherwise ensure clean VF
    if enabled then
        local api_ok = is_gpu_api_d3d11_compatible()
        if not api_ok then
            remove_vsr_filter("Pre-start cleanup before switching to d3d11")
            mp.set_property("gpu-api", "d3d11")
        end
    else
        remove_vsr_filter("Persisted state disabled on start-file")
    end

    log_verbose("start-file initialized: persisted state = " .. (enabled and "1" or "0"))
end

local function on_file_loaded()
    if is_headless() then return end
    local enabled = read_persisted_state()
    state.user_enabled = enabled
    mp.set_property_bool("user-data/rtx-vsr-persisted-enabled", enabled)
    if enabled and not state.bypassed_for_file then
        evaluate_vsr(false)
    else
        remove_vsr_filter("Persisted state disabled on stream start")
    end
    log("Stream loaded: RTX VSR " .. ((enabled and state.active) and "Engaged (State: 1)" or (enabled and "Standby (State: 1)" or "Unloaded (State: 0)")))
end

local function on_end_file()
    if is_headless() then return end
    -- Remove @rtx_vsr between streams so stale d3d11vpp filters never persist across idle/VO transitions
    remove_vsr_filter("Stream ended")
    state.vsr_applied_this_file = false
    state.bypassed_for_file = false
    state.recovery_attempts = 0
end

mp.register_event("start-file", on_start_file)
mp.register_event("file-loaded", on_file_loaded)
mp.register_event("end-file", on_end_file)

-- Coordinate with profile-manager.lua clean-slate resets
mp.register_script_message("profile-begin", function()
    state.profile_resetting = true
end)

mp.register_script_message("profile-end", function()
    state.profile_resetting = false
    if state.user_enabled and not state.bypassed_for_file and is_playback_active() then
        evaluate_vsr(false)
    else
        remove_vsr_filter("State disabled")
    end
end)

-- Register keybind and script messages
mp.add_key_binding(nil, "toggle-vsr", toggle_vsr)
mp.register_script_message("toggle-vsr", toggle_vsr)
mp.register_script_message("toggle-rtx-vsr", toggle_vsr)
mp.register_script_message("rtx-vsr-toggle", toggle_vsr)

-- Initialize on script load (never attach d3d11vpp while idle)
local initial_enabled = read_persisted_state()
state.user_enabled = initial_enabled
mp.set_property_bool("user-data/rtx-vsr-persisted-enabled", initial_enabled)
mp.set_property_bool("user-data/rtx-vsr-active", false)

log(string.format("Loaded NVIDIA RTX Video Super Resolution controller (Persisted State: %s)", initial_enabled and "1 (Enabled)" or "0 (Disabled)"))
