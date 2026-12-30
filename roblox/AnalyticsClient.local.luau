-- One-shot platform reporter for Analytics (uses PreferredInput per Roblox best practices).
local GuiService = game:GetService("GuiService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local VRService = game:GetService("VRService")

local shared = ReplicatedStorage:WaitForChild("Shared", 15)
local ev = shared and shared:WaitForChild("AnalyticsUI", 15)
if not ev or not ev:IsA("RemoteEvent") then return end

local code = "plat_pc"
if VRService.VREnabled then
	code = "plat_vr"
elseif GuiService:IsTenFootInterface() then
	code = "plat_con"
elseif UserInputService.PreferredInput == Enum.PreferredInput.Touch then
	local cam = workspace.CurrentCamera
	local vp = cam and cam.ViewportSize or Vector2.new(800, 600)
	code = if math.min(vp.X, vp.Y) >= 650 then "plat_tab" else "plat_mob"
elseif UserInputService.PreferredInput == Enum.PreferredInput.Gamepad then
	code = "plat_con"
end

task.delay(1.5, function()
	ev:FireServer(code)
end)