-- VocalShifter Clipboard Pitch Envelope Importer Script
-- Version: 1.0.1
-- Function: Read VocalShifter Clipboard binary file and convert pitch correction data to Reaper pitch envelope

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

local function read_vocalshifter_file()
    -- Get correct temp directory
    local temp_dir = get_temp_path()
    
    -- Ensure path has trailing slash
    if not temp_dir:match("[/\\]$") then
        temp_dir = temp_dir .. "\\"
    end
    
    -- Build full file path
    local file_path = temp_dir .. "vocalshifter_tmp\\vocalshifter_id.clb"
    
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

local function add_pitch_envelope_to_item(item, points, global_offset)
    -- Get item's take
    local take = reaper.GetActiveTake(item)
    if not take then
        return false, 0
    end
    
    -- Get item position and length on timeline
    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local item_end = item_pos + item_len
    
    local relative_start_time = item_pos - global_offset
    
    -- Get or create pitch envelope
    local envelope = reaper.GetTakeEnvelopeByName(take, "Pitch")
    if not envelope then
        reaper.Main_OnCommand(41612, 0) -- Toggle to display take pitch envelope
        envelope = reaper.GetTakeEnvelopeByName(take, "Pitch")
    end
    
    if not envelope then
        -- 无法创建包络，跳过此Item
        return false, 0
    end
    
    -- Clear existing envelope points
    reaper.DeleteEnvelopePointRange(envelope, -math.huge, math.huge)
    
    -- Collect all non-disabled points within item time range
    local valid_points = {}
    for _, point in ipairs(points) do
        -- Check if edit is enabled
        if point.disabled == 0 then
            local point_time_in_item = point.time - relative_start_time
            
            if point_time_in_item >= 0 and point_time_in_item <= item_len then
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
        -- Add envelope point
        local added = reaper.InsertEnvelopePoint(
            envelope,        -- Envelope
            point.time,      -- Time position (relative to item start)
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
        reaper.InsertEnvelopePoint(envelope, 0, first_point.value, 0, 0, false, true)
        
        -- Add point at item end
        local last_point = valid_points[#valid_points]
        if last_point then
            reaper.InsertEnvelopePoint(
                envelope, 
                item_len, 
                last_point.value, 
                0, 0, false, true
            )
        end
    end
    
    -- Sort again
    reaper.Envelope_SortPoints(envelope)
    
    return true, added_points
end

local function main()
    local selected_item_count = reaper.CountSelectedMediaItems(0)
    if selected_item_count == 0 then
        reaper.ShowMessageBox("Please select at least one audio item", "Error", 0)
        return
    end
    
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
    local skipped_count = 0
    
    for _, item_info in ipairs(selected_items) do
        local success, added_points = add_pitch_envelope_to_item(item_info.item, points, earliest_time)
    end
    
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