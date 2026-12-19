local mp, utils, mp_options = require "mp", require "mp.utils", require "mp.options"

local options = {
    include_subs = false,
}
mp_options.read_options(options)

local function command(str)
    return string.format("script-message-to %s %s", mp.get_script_name(), str)
end

local function create_menu_data()
    return {
        type = "screenshot",
        title = "Screenshot",
        items = {
            {
                title = "Include subtitles",
                icon = options.include_subs and "check_box" or "check_box_outline_blank",
                value = command("toggle-subs"),
                keep_open = true,
                separator = true,
            },
            {
                title = "Save",
                value = command("screenshot"),
                bold = true,
            },
        },
    }
end

local function update_menu()
    mp.commandv("script-message-to", "uosc", "update-menu", utils.format_json(create_menu_data()))
end

mp.register_script_message("toggle-subs", function()
    options.include_subs = not options.include_subs
    update_menu()
end)

mp.register_script_message("screenshot", function()
    if options.include_subs then
        mp.command("no-osd async screenshot")
    else
        mp.command("no-osd async screenshot video")
    end
end)

mp.add_forced_key_binding(nil, "open-menu", function()
    options.include_subs = false
    mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json(create_menu_data()))
end)
