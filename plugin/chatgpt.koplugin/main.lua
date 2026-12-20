-- ChatGPT for KOReader on the Kobo Sage: the menu entry and the gesture actions; everything else is in chatgpt/.
local Dispatcher = require("dispatcher")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local Awake = require("chatgpt/awake")

Awake.install("chatgpt")

local ChatGPT = WidgetContainer:extend{
    name = "chatgpt",
    is_doc_only = false,
}

function ChatGPT:onDispatcherRegisterActions()
    Dispatcher:registerAction("chatgpt_open", { category = "none", event = "OpenChatGPT", title = "ChatGPT", general = true })
    Dispatcher:registerAction("chatgpt_book", { category = "none", event = "OpenChatGPTBook", title = "ChatGPT（書本模式）",
        general = true })
end

function ChatGPT:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- tests: open at start (the emulator)
    if os.getenv("CHATGPT_AUTOOPEN") and not ChatGPT.autoopened then
        ChatGPT.autoopened = true
        UIManager:scheduleIn(1, function() self:open(false) end)
    end
end

function ChatGPT:addToMainMenu(menu_items)
    menu_items.chatgpt = {
        text = "ChatGPT",
        sorting_hint = "tools",
        callback = function() self:open() end,
    }
end

function ChatGPT:open(book)
    if self.window and not self.window.closed then return end
    local ok, App = pcall(require, "chatgpt/ui/app")
    if not ok then
        logger.err("ChatGPT: cannot load", App)
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{ text = "ChatGPT 載入失敗：\n" .. tostring(App) })
        return
    end
    if book then G_reader_settings:saveSetting("chatgpt_book_on", true) end
    local ok2, win = pcall(App.new, App, {})
    if not ok2 then
        logger.err("ChatGPT: cannot open", win)
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{ text = "ChatGPT 開啟失敗：\n" .. tostring(win) })
        return
    end
    self.window = win
    UIManager:show(win)
end

function ChatGPT:onOpenChatGPT()
    self:open(false)
    return true
end

function ChatGPT:onOpenChatGPTBook()
    self:open(true)
    return true
end

return ChatGPT
