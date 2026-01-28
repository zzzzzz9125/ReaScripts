-- VocalShifter Clipboard Pitch Envelope Importer Script
-- Version: 1.1.0
-- Function: Read VocalShifter Clipboard binary file and convert pitch correction data to Reaper pitch envelope

-- =============== USER CONFIGURATION ===============
local ENABLE_STRETCH_MARKERS = true        -- Enable stretch marker detection
local ENABLE_CURSOR_OFFSET = false        -- Enable cursor-based time offset
local SHOW_CONFIG_DIALOG = true           -- Show configuration dialog
-- =================================================

local function get_temp_path()
    -- Method 1: Use os.getenv to get system environment variable
    local temp_path = os.getenv("TEMP")
    if temp_path then
        return temp_path
    end
    
    -- Method 2: Windows fallback path
    local username = os.getenv("USERNAME") or os.getenv("USER")
    if username then
        return "C:\\Users\\" .. username .. "\\AppData\\Local\\Temp"
    end
    
    -- Method 3: Linux/Mac fallback path
    return "/tmp"
end

local function find_vocalshifter_file()
    -- Get correct temp directory
    local temp_dir = get_temp_path()
    
    -- Ensure path has trailing slash
    if not temp_dir:match("[/\\]$") then
        temp_dir = temp_dir .. "\\"
    end
    
    local file1 = temp_dir .. "vocalshifter_tmp\\vocalshifter_id.clb"
    local file2 = temp_dir .. "vocalshifter_tmp\\vocalshifter_le_id.clb"
    
    -- Check if files exist
    local handle1 = io.open(file1, "rb")
    local file1_exists = (handle1 ~= nil)
    if handle1 then handle1:close() end
    
    local handle2 = io.open(file2, "rb")
    local file2_exists = (handle2 ~= nil)
    if handle2 then handle2:close() end
    
    -- Return appropriate file based on existence and modification time
    if not file1_exists and not file2_exists then
        return nil
    elseif file1_exists and not file2_exists then
        return file1
    elseif file2_exists and not file1_exists then
        return file2
    else
        -- Both files exist, compare modification times
        -- Use PowerShell to compare LastWriteTime
        local ps_cmd = string.format(
            'powershell -NoProfile -Command "if ((Get-Item \'%s\').LastWriteTime -gt (Get-Item \'%s\').LastWriteTime) { Write-Host 1 } else { Write-Host 2 }"',
            file1, file2
        )
        local handle = io.popen(ps_cmd)
        if handle then
            local result = handle:read("*a"):gsub("\n", ""):gsub("\r", "")
            handle:close()
            
            if result == "1" then
                return file1
            else
                return file2
            end
        end
        
        -- Fallback to file1 if PowerShell fails
        return file1
    end
end

local function read_vocalshifter_file()
    -- Find VocalShifter file
    local file_path = find_vocalshifter_file()
    if not file_path then
        reaper.ShowMessageBox("VocalShifter clipboard file not found.\nLooking for: vocalshifter_id.clb or vocalshifter_le_id.clb", "Error", 0)
        return nil
    end
    
    -- Try to read file
    local file, err = io.open(file_path, "rb")
    if not file then
        reaper.ShowMessageBox("File not found: " .. file_path .. "\nError: " .. (err or "Unknown error"), "Error", 0)
        return nil
    end
    
    -- Read entire file
    local data = file:read("*all")
    file:close()
    
    -- Check data size validity
    local data_size = #data
    if data_size == 0 then
        reaper.ShowMessageBox("File is empty", "Error", 0)
        return nil
    end
    
    if data_size % 0x80 ~= 0 then
        reaper.ShowMessageBox(string.format(
            "File size incorrect: %d bytes (should be multiple of 0x80)", 
            data_size
        ), "Warning", 0)
    end
    
    return data, data_size
end

local function bytes_to_double_le(bytes, offset)
    -- Simple and reliable byte to double conversion
    
    local bytes_table = {}
    for i = 1, 8 do
        bytes_table[i] = string.byte(bytes, offset + i - 1)
        if not bytes_table[i] then
            return 0.0
        end
    end
    
    -- Little endian: least significant byte first
    -- Combine 64-bit integer
    local low = bytes_table[1] + bytes_table[2] * 256 + 
                bytes_table[3] * 65536 + bytes_table[4] * 16777216
    local high = bytes_table[5] + bytes_table[6] * 256 + 
                 bytes_table[7] * 65536 + bytes_table[8] * 16777216
    
    -- Separate sign, exponent and mantissa bits
    local sign = (high & 0x80000000) ~= 0 and -1 or 1
    local exponent = ((high >> 20) & 0x7FF) - 1023
    local mantissa_high = high & 0xFFFFF
    local mantissa = mantissa_high * 4294967296 + low
    
    -- Special values handling
    if exponent == 1024 then  -- Infinity or NaN
        if mantissa == 0 then
            return sign * math.huge
        else
            return 0/0  -- NaN
        end
    elseif exponent == -1023 then  -- Denormalized number
        if mantissa == 0 then
            return 0.0 * sign
        else
            return sign * mantissa * 2^(-1074)  -- 2^(-52 - 1022)
        end
    end
    
    -- Normalized number
    return sign * (1 + mantissa / 2^52) * 2^exponent
end

local function parse_vocalshifter_data(data)
    local points = {}
    local data_size = #data
    local num_points = math.floor(data_size / 0x80)
    
    -- Each 0x80 bytes is one sample point
    for point_index = 0, num_points - 1 do
        local base_offset = point_index * 0x80 + 1
        
        -- Extract 16 double values
        local doubles = {}
        for j = 0, 15 do
            local offset = base_offset + j * 8
            local double_value = bytes_to_double_le(data, offset)
            doubles[j + 1] = double_value
        end
        
        -- Create sample point object
        local point = {
            time = doubles[1],          -- Start time (seconds)
            disabled = doubles[2],      -- Edit disabled (1=yes, 0=no)
            pitch_corrected = doubles[3],  -- Corrected pitch in cents
            pitch_original = doubles[8]    -- Original pitch in cents
        }
        
        -- Validate data
        if point.time and point.time >= 0 then
            table.insert(points, point)
        end
    end
    
    return points
end

local function get_global_cursor_offset(selected_items)
    if not ENABLE_CURSOR_OFFSET then
        return 0
    end
    
    local cursor_pos = reaper.GetCursorPosition()
    
    -- Find earliest start and latest end among selected items
    local earliest_start = math.huge
    local latest_end = -math.huge
    
    for _, item_info in ipairs(selected_items) do
        local item = item_info.item
        local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        local item_end = item_pos + item_len
        
        if item_pos < earliest_start then
            earliest_start = item_pos
        end
        if item_end > latest_end then
            latest_end = item_end
        end
    end
    
    -- Check if cursor is within selected items range
    if cursor_pos >= earliest_start and cursor_pos <= latest_end then
        return cursor_pos - earliest_start
    end
    
    return 0
end

local function process_stretch_markers_for_item(take, points_in_item, global_offset)
    if not ENABLE_STRETCH_MARKERS then
        return false
    end
    
    local DEFAULT_INTERVAL = 0.005  -- VocalShifter default interval in seconds
    local stretch_markers = {}
    
    -- Sort points by time
    table.sort(points_in_item, function(a, b)
        return a.time < b.time
    end)
    
    -- Calculate stretch rates between consecutive points
    local last_rate = 1.0
    local last_time = points_in_item[1] and points_in_item[1].time or 0
    local has_first_rate = false
    local needs_stretch = false

    for i = 2, #points_in_item do
        local current_time = points_in_item[i].time
        local time_diff = current_time - last_time

        -- Skip invalid or zero-length segments
        if time_diff > 0 then
            local rate = DEFAULT_INTERVAL / time_diff

            if not has_first_rate then
                last_rate = rate
                has_first_rate = true
            end

            if math.abs(rate - 1.0) > 0.0001 then
                needs_stretch = true
            end

            -- If rate is different from last rate, add a stretch marker
            if math.abs(rate - last_rate) > 0.0001 then
                table.insert(stretch_markers, {
                    time = last_time - global_offset,  -- Relative to item start
                    rate = last_rate
                })
                last_rate = rate
            end
        end

        last_time = current_time
    end

    -- No valid stretch or no need to stretch
    if not has_first_rate or not needs_stretch then
        return false
    end

    -- Add the last stretch marker
    table.insert(stretch_markers, {
        time = last_time - global_offset,
        rate = last_rate
    })
    
    -- Remove existing stretch markers
    local num_existing = reaper.GetTakeNumStretchMarkers(take)
    for i = num_existing - 1, 0, -1 do
        reaper.DeleteTakeStretchMarkers(take, i)
    end
    
    -- First, add markers at original positions
    local marker_indices = {}
    for i, marker in ipairs(stretch_markers) do
        local idx = reaper.SetTakeStretchMarker(take, -1, marker.time)
        if idx >= 0 then
            marker_indices[i] = idx
        end
    end
    
    -- Calculate new positions based on stretch rates
    local accumulated_time = 0
    local last_marker_time = 0
    local last_marker_idx = -1
    
    for i, marker in ipairs(stretch_markers) do
        local idx = marker_indices[i]
        if idx and idx >= 0 then
            -- Calculate time since last marker
            local segment_time = marker.time - last_marker_time
            local stretched_segment_time = segment_time / marker.rate
            
            accumulated_time = accumulated_time + stretched_segment_time
            local new_position = accumulated_time
            
            -- Update stretch marker position
            reaper.SetTakeStretchMarker(take, idx, new_position)
            
            last_marker_time = marker.time
            last_marker_idx = idx
        end
    end
    
    -- Adjust item length based on total stretched time
    if #stretch_markers > 0 then
        local item = reaper.GetMediaItemTake_Item(take)
        local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        
        -- Calculate total stretched length
        local total_original_time = stretch_markers[#stretch_markers].time
        local total_stretched_time = 0
        local last_time = 0
        
        for i, marker in ipairs(stretch_markers) do
            local segment_time = marker.time - last_time
            total_stretched_time = total_stretched_time + (segment_time / marker.rate)
            last_time = marker.time
        end
        
        -- Update item length
        reaper.SetMediaItemInfo_Value(item, "D_LENGTH", total_stretched_time)
        
        return true
    end
    
    return false
end

local function add_pitch_envelope_to_item(item, points, global_offset, cursor_offset)
    -- Get item's take
    local take = reaper.GetActiveTake(item)
    if not take then
        return false, 0, 0
    end
    
    -- Get item position and length on timeline
    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local item_end = item_pos + item_len
    
    -- Apply cursor offset if enabled
    local adjusted_global_offset = global_offset + cursor_offset
    local relative_start_time = item_pos - adjusted_global_offset
    
    -- Collect points for stretch processing (stretch ignores disabled)
    local points_in_item = {}
    for _, point in ipairs(points) do
        local point_time_in_item = point.time - relative_start_time

        if point_time_in_item >= 0 and point_time_in_item <= item_len then
            table.insert(points_in_item, {
                time = point.time,
                disabled = point.disabled,
                pitch_corrected = point.pitch_corrected,
                pitch_original = point.pitch_original
            })
        end
    end

    -- Process stretch markers BEFORE pitch envelope
    local stretch_applied = false
    if ENABLE_STRETCH_MARKERS then
        stretch_applied = process_stretch_markers_for_item(take, points_in_item, relative_start_time)

        -- If stretch markers were applied, we need to update item length
        if stretch_applied then
            item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            item_end = item_pos + item_len
        end
    end

    -- If take has stretch markers, force tonal-optimized mode
    local stretch_count = reaper.GetTakeNumStretchMarkers(take)
    if stretch_count and stretch_count > 0 then
        reaper.SetMediaItemTakeInfo_Value(take, "I_STRETCHFLAGS", 2)
    end

    -- Get or create pitch envelope
    local envelope = reaper.GetTakeEnvelopeByName(take, "Pitch")
    if not envelope then
        reaper.Main_OnCommand(41612, 0) -- Toggle to display take pitch envelope
        envelope = reaper.GetTakeEnvelopeByName(take, "Pitch")
    end

    if not envelope then
        return false, 0, 0
    end

    -- Clear existing envelope points
    reaper.DeleteEnvelopePointRange(envelope, -math.huge, math.huge)

    -- Get item's playback rate to adjust envelope timing
    local playback_rate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
    if not playback_rate or playback_rate <= 0 then
        playback_rate = 1.0
    end

    -- Collect points within the (possibly stretched) item's time range
    local valid_points = {}
    for _, point in ipairs(points) do
        local point_time_in_item = point.time - relative_start_time

        if point_time_in_item >= 0 and point_time_in_item <= item_len then
            -- Check if pitch edit is enabled
            if point.disabled == 0 then
                -- Calculate relative pitch (semitones)
                local semitones = (point.pitch_corrected - point.pitch_original) / 100

                table.insert(valid_points, {
                    time = point_time_in_item,
                    value = semitones
                })
            end
        end
    end

    -- Sort by relative time
    table.sort(valid_points, function(a, b)
        return a.time < b.time
    end)

    -- Add envelope points with linear interpolation
    local added_points = 0
    for _, point in ipairs(valid_points) do
        -- Adjust time based on playback rate
        -- Lower playback rate means slower playback, so envelope points need to be spread out more
        local adjusted_time = point.time * playback_rate
        
        -- Add envelope point
        local added = reaper.InsertEnvelopePoint(
            envelope,        -- Envelope
            adjusted_time,   -- Time position (relative to item start), adjusted for playback rate
            point.value,     -- Envelope value
            0,               -- Shape (0=linear)
            0,               -- Tension
            false,           -- Selected
            true             -- No sorting (sort later)
        )
        
        if added then
            added_points = added_points + 1
        end
    end
    
    -- Sort envelope points
    reaper.Envelope_SortPoints(envelope)
    
    -- Add start and end points to ensure full range
    if added_points > 0 then
        -- Add point at item start
        local first_point = valid_points[1]
        if first_point then
            local adjusted_start_time = first_point.time * playback_rate
            reaper.InsertEnvelopePoint(envelope, 0, first_point.value, 0, 0, false, true)
        end
        
        -- Add point at item end
        local last_point = valid_points[#valid_points]
        if last_point then
            local adjusted_end_time = last_point.time * playback_rate
            reaper.InsertEnvelopePoint(
                envelope, 
                item_len * playback_rate,
                last_point.value, 
                0, 0, false, true
            )
        end
    end
    
    -- Sort again
    reaper.Envelope_SortPoints(envelope)
    
    return true, added_points, stretch_applied and 1 or 0
end

local function show_config_dialog()
    if not SHOW_CONFIG_DIALOG then
        return ENABLE_STRETCH_MARKERS, ENABLE_CURSOR_OFFSET
    end
    
    local title = "VocalShifter Import Configuration"
    
    local retval, user_input = reaper.GetUserInputs(title, 2, 
        "Enable stretch markers (1/0 = Y/N),Enable cursor offset (1/0 = Y/N)", 
        string.format("%d,%d", ENABLE_STRETCH_MARKERS and 1 or 0, ENABLE_CURSOR_OFFSET and 1 or 0))
    
    -- If user clicked Cancel, return nil to signal cancellation
    if not retval then
        return nil, nil
    end
    
    -- Parse user input
    local parts = {}
    for part in user_input:gmatch("[^,]+") do
        table.insert(parts, tonumber(part))
    end
    
    if #parts >= 2 then
        return parts[1] == 1, parts[2] == 1
    end
    
    return ENABLE_STRETCH_MARKERS, ENABLE_CURSOR_OFFSET
end

local function main()
    local selected_item_count = reaper.CountSelectedMediaItems(0)
    if selected_item_count == 0 then
        reaper.ShowMessageBox("Please select at least one audio item", "Error", 0)
        return
    end
    
    -- Show configuration dialog
    local enable_stretch, enable_cursor = show_config_dialog()
    
    -- If user cancelled the dialog, exit script
    if enable_stretch == nil then
        return
    end
    
    ENABLE_STRETCH_MARKERS = enable_stretch
    ENABLE_CURSOR_OFFSET = enable_cursor
    
    local earliest_time = math.huge
    local selected_items = {}
    
    for i = 0, selected_item_count - 1 do
        local item = reaper.GetSelectedMediaItem(0, i)
        if item then
            local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            table.insert(selected_items, {item = item, pos = item_pos})
            
            if item_pos < earliest_time then
                earliest_time = item_pos
            end
        end
    end
    
    table.sort(selected_items, function(a, b)
        return a.pos < b.pos
    end)
    
    -- Get cursor offset
    local cursor_offset = get_global_cursor_offset(selected_items)
    
    -- Read VocalShifter file
    local data, data_size = read_vocalshifter_file()
    if not data then return end
    
    -- Parse data
    local points = parse_vocalshifter_data(data)
    
    if #points == 0 then
        reaper.ShowMessageBox("No valid sample points found", "Error", 0)
        return
    end
    
    local processed_count = 0
    local stretch_applied_count = 0
    
    for _, item_info in ipairs(selected_items) do
        local success, added_points, stretch_applied = add_pitch_envelope_to_item(
            item_info.item, points, earliest_time, cursor_offset)
        
        if success then
            processed_count = processed_count + 1
            if stretch_applied > 0 then
                stretch_applied_count = stretch_applied_count + 1
            end
        end
    end
    
    -- Show summary
    --[[ local summary = string.format(
        "Processed %d item(s).\n", processed_count)
    
    if ENABLE_STRETCH_MARKERS then
        summary = summary .. string.format("Stretch markers applied to %d item(s).", stretch_applied_count)
    end
    
    reaper.ShowMessageBox(summary, "Import Complete", 0) ]]
    
    -- Update UI
    reaper.UpdateArrange()
    reaper.UpdateTimeline()
end

-- Run script
reaper.PreventUIRefresh(1)
reaper.Undo_BeginBlock()
main()
reaper.Undo_EndBlock("Import VocalShifter Pitch Envelope to Multiple Items", -1)
reaper.PreventUIRefresh(-1)