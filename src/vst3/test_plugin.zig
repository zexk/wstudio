const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");

const instrument_id = abi.uid(0x57535449, 0x4E535452, 0x554D454E, 0x54000001);
const effect_id = abi.uid(0x57535445, 0x46464543, 0x54000000, 0x00000001);
const mono_effect_id = abi.uid(0x5753544D, 0x4F4E4F46, 0x58000000, 0x00000001);
const instrument_controller_id = abi.uid(0x57534349, 0x4E535452, 0x554D454E, 0x54000001);
const effect_controller_id = abi.uid(0x57534345, 0x46464543, 0x54000000, 0x00000001);
const mono_controller_id = abi.uid(0x5753434D, 0x4F4E4F46, 0x58000000, 0x00000001);

fn copyText(destination: []u8, source: []const u8) void {
    @memcpy(destination[0..source.len], source);
    destination[source.len] = 0;
}

fn queryInterface(_: *anyopaque, iid: *const abi.Tuid, object: *?*anyopaque) callconv(abi.abi_callconv) abi.Result {
    if (std.mem.eql(u8, iid, &abi.plugin_factory_iid) or std.mem.eql(u8, iid, &abi.plugin_factory_2_iid)) {
        object.* = @ptrCast(&factory);
        return 0;
    }
    object.* = null;
    return -1;
}

fn addRef(_: *anyopaque) callconv(abi.abi_callconv) u32 {
    return 1;
}

fn release(_: *anyopaque) callconv(abi.abi_callconv) u32 {
    return 1;
}

fn getFactoryInfo(_: *anyopaque, info: *abi.FactoryInfo) callconv(abi.abi_callconv) abi.Result {
    info.* = std.mem.zeroes(abi.FactoryInfo);
    copyText(&info.vendor, "wstudio");
    return 0;
}

fn countClasses(_: *anyopaque) callconv(abi.abi_callconv) i32 {
    return 3;
}

fn getClassInfo(_: *anyopaque, _: i32, _: *abi.ClassInfo) callconv(abi.abi_callconv) abi.Result {
    return -1;
}

fn createInstance(_: *anyopaque, cid: [*]const u8, iid: [*]const u8, object: *?*anyopaque) callconv(abi.abi_callconv) abi.Result {
    const instance = if (std.mem.eql(u8, cid[0..16], &instrument_id) or std.mem.eql(u8, cid[0..16], &instrument_controller_id)) &instrument else if (std.mem.eql(u8, cid[0..16], &effect_id) or std.mem.eql(u8, cid[0..16], &effect_controller_id)) &effect else if (std.mem.eql(u8, cid[0..16], &mono_effect_id) or std.mem.eql(u8, cid[0..16], &mono_controller_id)) &mono_effect else return -1;
    if (std.mem.eql(u8, iid[0..16], &abi.component_iid)) object.* = @ptrCast(&instance.component) else if (std.mem.eql(u8, iid[0..16], &abi.edit_controller_iid)) object.* = @ptrCast(&instance.controller) else return -1;
    return 0;
}

fn getClassInfo2(_: *anyopaque, index: i32, info: *abi.ClassInfo2) callconv(abi.abi_callconv) abi.Result {
    info.* = std.mem.zeroes(abi.ClassInfo2);
    info.cardinality = 1;
    copyText(&info.category, "Audio Module Class");
    copyText(&info.vendor, "wstudio");
    switch (index) {
        0 => {
            info.cid = instrument_id;
            copyText(&info.name, "wstudio VST3 Test Instrument");
            copyText(&info.subcategories, "Instrument|Synth");
        },
        1 => {
            info.cid = effect_id;
            copyText(&info.name, "wstudio VST3 Test Effect");
            copyText(&info.subcategories, "Fx");
        },
        2 => {
            info.cid = mono_effect_id;
            copyText(&info.name, "wstudio VST3 Test Mono Effect");
            copyText(&info.subcategories, "Fx");
        },
        else => return -1,
    }
    return 0;
}

var factory_vtable: abi.PluginFactory2VTable = .{
    .query_interface = queryInterface,
    .add_ref = addRef,
    .release = release,
    .get_factory_info = getFactoryInfo,
    .count_classes = countClasses,
    .get_class_info = getClassInfo,
    .create_instance = createInstance,
    .get_class_info_2 = getClassInfo2,
};
var factory: abi.PluginFactory2 = .{ .vtable = &factory_vtable };

const ComponentFace = struct { vtable: *const abi.ComponentVTable, owner: *Instance };
const ProcessorFace = struct { vtable: *const abi.AudioProcessorVTable, owner: *Instance };
const ControllerFace = struct { vtable: *const abi.EditControllerVTable, owner: *Instance };
const MappingFace = struct { vtable: *const abi.MidiMappingVTable, owner: *Instance };
const Instance = struct { component: ComponentFace, processor: ProcessorFace, controller: ControllerFace, mapping: MappingFace, instrument: bool, channels: u8, param: f64 = 1, handler: ?*abi.ComponentHandler = null };
var instrument: Instance = undefined;
var effect: Instance = undefined;
var mono_effect: Instance = undefined;

fn componentOwner(raw: *anyopaque) *Instance {
    return (@as(*ComponentFace, @ptrCast(@alignCast(raw)))).owner;
}
fn processorOwner(raw: *anyopaque) *Instance {
    return (@as(*ProcessorFace, @ptrCast(@alignCast(raw)))).owner;
}
fn componentQuery(raw: *anyopaque, iid: *const abi.Tuid, object: *?*anyopaque) callconv(abi.abi_callconv) abi.Result {
    const owner = componentOwner(raw);
    if (owner.channels == 1 and std.mem.eql(u8, iid, &abi.edit_controller_iid)) {
        object.* = @ptrCast(&owner.controller);
        return 0;
    }
    if (std.mem.eql(u8, iid, &abi.component_iid)) object.* = @ptrCast(&owner.component) else if (std.mem.eql(u8, iid, &abi.audio_processor_iid)) object.* = @ptrCast(&owner.processor) else {
        object.* = null;
        return -1;
    }
    return 0;
}
fn initialize(_: *anyopaque, context: ?*abi.FUnknown) callconv(abi.abi_callconv) abi.Result {
    const host = context orelse return -1;
    var raw: ?*anyopaque = null;
    if (host.vtable.query_interface(host, &abi.host_application_iid, &raw) != 0) return -1;
    const application: *abi.HostApplication = @ptrCast(@alignCast(raw orelse return -1));
    var name: [128]u16 = undefined;
    if (application.vtable.get_name(application, &name) != 0 or name[0] != 'w') return -1;
    return 0;
}
fn terminate(_: *anyopaque) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn getController(raw: *anyopaque, id: *abi.Tuid) callconv(abi.abi_callconv) abi.Result {
    const owner = componentOwner(raw);
    if (owner.channels == 1) return abi.not_implemented;
    id.* = if (owner.instrument) instrument_controller_id else effect_controller_id;
    return 0;
}
fn setIoMode(_: *anyopaque, _: i32) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
/// The stereo effect declares a sidechain input bus and an aux output bus on
/// top of its main pair, the way real sidechain and multi-out plugins do.
/// The host only wires audio to bus 0, but it must still hand this plugin
/// real buffers for bus 1 - `process` below reads and writes them, so a host
/// that passes short arrays or null pointers crashes the integration test.
fn busCount(owner: *const Instance, direction: i32) i32 {
    if (direction == 0 and owner.instrument) return 0;
    return if (owner.channels == 2 and !owner.instrument) 2 else 1;
}
fn getBusCount(raw: *anyopaque, media: i32, direction: i32) callconv(abi.abi_callconv) i32 {
    if (media != 0) return 0;
    return busCount(componentOwner(raw), direction);
}
fn getBusInfo(raw: *anyopaque, media: i32, direction: i32, index: i32, info: *abi.BusInfo) callconv(abi.abi_callconv) abi.Result {
    const owner = componentOwner(raw);
    if (media != 0 or index < 0 or index >= busCount(owner, direction)) return -1;
    info.* = std.mem.zeroes(abi.BusInfo);
    info.media_type = 0;
    info.direction = direction;
    info.channel_count = owner.channels;
    info.bus_type = if (index == 0) 0 else 1; // kAux for the extra buses
    info.flags = if (index == 0) 1 else 0; // only the main bus defaults active
    return 0;
}
fn noRouting(_: *anyopaque, _: *anyopaque, _: *anyopaque) callconv(abi.abi_callconv) abi.Result {
    return -1;
}
fn activateBus(_: *anyopaque, _: i32, _: i32, _: i32, _: u8) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn setActive(_: *anyopaque, _: u8) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn streamWrite(stream_raw: *anyopaque, value: f64) abi.Result {
    const stream: *abi.Stream = @ptrCast(@alignCast(stream_raw));
    var written: i32 = 0;
    return stream.vtable.write(stream, &value, @sizeOf(f64), &written);
}
fn streamRead(stream_raw: *anyopaque, value: *f64) abi.Result {
    const stream: *abi.Stream = @ptrCast(@alignCast(stream_raw));
    var read_count: i32 = 0;
    return stream.vtable.read(stream, value, @sizeOf(f64), &read_count);
}
fn componentSetState(raw: *anyopaque, stream: *anyopaque) callconv(abi.abi_callconv) abi.Result {
    return streamRead(stream, &componentOwner(raw).param);
}
fn componentGetState(raw: *anyopaque, stream: *anyopaque) callconv(abi.abi_callconv) abi.Result {
    return streamWrite(stream, componentOwner(raw).param);
}

var component_vtable: abi.ComponentVTable = .{
    .query_interface = componentQuery,
    .add_ref = addRef,
    .release = release,
    .initialize = initialize,
    .terminate = terminate,
    .get_controller_class_id = getController,
    .set_io_mode = setIoMode,
    .get_bus_count = getBusCount,
    .get_bus_info = getBusInfo,
    .get_routing_info = noRouting,
    .activate_bus = activateBus,
    .set_active = setActive,
    .set_state = componentSetState,
    .get_state = componentGetState,
};

fn processorQuery(raw: *anyopaque, iid: *const abi.Tuid, object: *?*anyopaque) callconv(abi.abi_callconv) abi.Result {
    return componentQuery(&processorOwner(raw).component, iid, object);
}
fn setBusArrangements(_: *anyopaque, _: ?[*]u64, _: i32, _: ?[*]u64, _: i32) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn getBusArrangement(_: *anyopaque, _: i32, _: i32, arrangement: *u64) callconv(abi.abi_callconv) abi.Result {
    arrangement.* = 3;
    return 0;
}
fn canProcess(_: *anyopaque, size: i32) callconv(abi.abi_callconv) abi.Result {
    return if (size == 0) 0 else -1;
}
fn latency(raw: *anyopaque) callconv(abi.abi_callconv) u32 {
    return if (processorOwner(raw).param == 0.25) 11 else 7;
}
fn setup(_: *anyopaque, _: *abi.ProcessSetup) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn setProcessing(_: *anyopaque, _: u8) callconv(abi.abi_callconv) abi.Result {
    return abi.not_implemented;
}
fn process(raw: *anyopaque, data: *abi.ProcessData) callconv(abi.abi_callconv) abi.Result {
    const owner = processorOwner(raw);
    const changes: *abi.ParameterChanges = @ptrCast(@alignCast(data.input_parameter_changes.?));
    for (0..@as(usize, @intCast(changes.vtable.get_parameter_count(changes)))) |i| {
        const queue = changes.vtable.get_parameter_data(changes, @intCast(i)) orelse continue;
        if (queue.vtable.get_parameter_id(queue) != 100) continue;
        var offset: i32 = 0;
        var value: f64 = 0;
        if (queue.vtable.get_point(queue, 0, &offset, &value) == 0) owner.param = value;
    }
    const frames: usize = @intCast(data.num_samples);
    // Every bus this plugin declares must arrive with usable buffers, and the
    // ones the host does not wire up must arrive silent.
    if (data.num_inputs != busCount(owner, 0) or data.num_outputs != busCount(owner, 1)) return -1;
    var bus: usize = 1;
    while (bus < @as(usize, @intCast(data.num_inputs))) : (bus += 1) {
        const aux = &data.inputs.?[bus];
        for (0..@as(usize, @intCast(aux.num_channels))) |channel|
            for (0..frames) |frame| if (aux.buffers.channel_buffers_32[channel][frame] != 0) return -1;
    }
    bus = 1;
    while (bus < @as(usize, @intCast(data.num_outputs))) : (bus += 1) {
        const aux = &data.outputs.?[bus];
        for (0..@as(usize, @intCast(aux.num_channels))) |channel|
            for (0..frames) |frame| {
                aux.buffers.channel_buffers_32[channel][frame] = 99;
            };
    }
    const output = &data.outputs.?[0];
    const events: *abi.EventList = @ptrCast(@alignCast(data.input_events.?));
    const context: *abi.ProcessContext = @ptrCast(@alignCast(data.process_context.?));
    var instrument_value: f32 = if (events.vtable.get_event_count(events) > 0) @floatCast(context.tempo / 480.0) else 0;
    for (0..@as(usize, @intCast(events.vtable.get_event_count(events)))) |index| {
        var event: abi.Event = undefined;
        if (events.vtable.get_event(events, @intCast(index), &event) == 0 and event.event_type == abi.event_note_expression_value) {
            const expression = event.payload.note_expression_value;
            if (expression.type_id == abi.note_expression_tuning and expression.note_id == 60)
                instrument_value = @floatCast(expression.value);
        }
    }
    for (0..frames) |frame| for (0..@as(usize, @intCast(output.num_channels))) |channel| {
        output.buffers.channel_buffers_32[channel][frame] = if (owner.instrument) instrument_value * @as(f32, @floatCast(owner.param)) else data.inputs.?[0].buffers.channel_buffers_32[channel][frame] * 2 * @as(f32, @floatCast(owner.param));
    };
    return 0;
}
fn tail(_: *anyopaque) callconv(abi.abi_callconv) u32 {
    return 0;
}
var processor_vtable: abi.AudioProcessorVTable = .{
    .query_interface = processorQuery,
    .add_ref = addRef,
    .release = release,
    .set_bus_arrangements = setBusArrangements,
    .get_bus_arrangement = getBusArrangement,
    .can_process_sample_size = canProcess,
    .get_latency_samples = latency,
    .setup_processing = setup,
    .set_processing = setProcessing,
    .process = process,
    .get_tail_samples = tail,
};

fn controllerOwner(raw: *anyopaque) *Instance {
    return (@as(*ControllerFace, @ptrCast(@alignCast(raw)))).owner;
}
fn controllerQuery(raw: *anyopaque, iid: *const abi.Tuid, object: *?*anyopaque) callconv(abi.abi_callconv) abi.Result {
    if (std.mem.eql(u8, iid, &abi.midi_mapping_iid)) {
        object.* = @ptrCast(&controllerOwner(raw).mapping);
        return 0;
    }
    if (!std.mem.eql(u8, iid, &abi.edit_controller_iid)) {
        object.* = null;
        return -1;
    }
    object.* = raw;
    return 0;
}
fn mappingOwner(raw: *anyopaque) *Instance {
    return (@as(*MappingFace, @ptrCast(@alignCast(raw)))).owner;
}
fn mappingQuery(raw: *anyopaque, iid: *const abi.Tuid, object: *?*anyopaque) callconv(abi.abi_callconv) abi.Result {
    if (!std.mem.eql(u8, iid, &abi.midi_mapping_iid)) {
        object.* = null;
        return -1;
    }
    object.* = raw;
    return 0;
}
fn midiAssignment(_: *anyopaque, bus: i32, channel: i16, controller_number: i16, id: *u32) callconv(abi.abi_callconv) abi.Result {
    if (bus != 0 or channel != 0 or (controller_number != 1 and controller_number != 129)) return -1;
    id.* = 100;
    return 0;
}
var mapping_vtable: abi.MidiMappingVTable = .{ .query_interface = mappingQuery, .add_ref = addRef, .release = release, .get_midi_controller_assignment = midiAssignment };
fn getParameterCount(_: *anyopaque) callconv(abi.abi_callconv) i32 {
    return 1;
}
fn getParameterInfo(_: *anyopaque, index: i32, info: *abi.ParameterInfo) callconv(abi.abi_callconv) abi.Result {
    if (index != 0) return -1;
    info.* = std.mem.zeroes(abi.ParameterInfo);
    info.id = 100;
    for ("Gain", 0..) |byte, i| info.title[i] = byte;
    info.default_normalized_value = 1;
    info.flags = 1;
    return 0;
}
fn getString(_: *anyopaque, id: u32, value: f64, output: *[128]u16) callconv(abi.abi_callconv) abi.Result {
    if (id != 100) return -1;
    output.* = std.mem.zeroes([128]u16);
    const percent: u8 = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 100));
    var ascii: [4]u8 = undefined;
    const text = std.fmt.bufPrint(&ascii, "{d}%", .{percent}) catch return -1;
    for (text, 0..) |byte, i| output[i] = byte;
    return 0;
}
fn valueFromString(_: *anyopaque, _: u32, _: [*]u16, _: *f64) callconv(abi.abi_callconv) abi.Result {
    return -1;
}
fn identity(_: *anyopaque, _: u32, value: f64) callconv(abi.abi_callconv) f64 {
    return value;
}
fn getNormalized(raw: *anyopaque, id: u32) callconv(abi.abi_callconv) f64 {
    return if (id == 100) controllerOwner(raw).param else 0;
}
fn setNormalized(raw: *anyopaque, id: u32, value: f64) callconv(abi.abi_callconv) abi.Result {
    if (id != 100) return -1;
    const owner = controllerOwner(raw);
    owner.param = value;
    if (value == 0.25) {
        if (owner.handler) |handler| _ = handler.vtable.restart_component(handler, 2);
    }
    return 0;
}
fn setHandler(raw: *anyopaque, handler: ?*abi.ComponentHandler) callconv(abi.abi_callconv) abi.Result {
    controllerOwner(raw).handler = handler;
    return 0;
}
fn controllerSetState(raw: *anyopaque, stream: *anyopaque) callconv(abi.abi_callconv) abi.Result {
    return streamRead(stream, &controllerOwner(raw).param);
}
fn controllerGetState(raw: *anyopaque, stream: *anyopaque) callconv(abi.abi_callconv) abi.Result {
    if (controllerOwner(raw) == &mono_effect) return -1;
    return streamWrite(stream, controllerOwner(raw).param);
}
fn viewQuery(raw: *anyopaque, iid: *const abi.Tuid, object: *?*anyopaque) callconv(abi.abi_callconv) abi.Result {
    if (std.mem.eql(u8, iid, &abi.f_unknown_iid) or std.mem.eql(u8, iid, &abi.plug_view_iid)) {
        object.* = raw;
        return 0;
    }
    object.* = null;
    return -1;
}
fn viewPlatform(_: *anyopaque, platform: [*:0]const u8) callconv(abi.abi_callconv) abi.Result {
    const supported = switch (builtin.os.tag) {
        .windows => "HWND",
        .macos => "NSView",
        else => "X11EmbedWindowID",
    };
    return if (std.mem.eql(u8, std.mem.span(platform), supported)) 0 else 1;
}
fn viewAttached(_: *anyopaque, _: *anyopaque, _: [*:0]const u8) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn viewResult(_: *anyopaque) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn viewWheel(_: *anyopaque, _: f32) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn viewKey(_: *anyopaque, _: u16, _: i16, _: i16) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn viewSize(_: *anyopaque, rect: *abi.ViewRect) callconv(abi.abi_callconv) abi.Result {
    rect.* = .{ .left = 0, .top = 0, .right = 320, .bottom = 200 };
    return 0;
}
fn viewFocus(_: *anyopaque, _: u8) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn viewFrame(_: *anyopaque, _: ?*abi.PlugFrame) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
fn viewConstraint(_: *anyopaque, _: *abi.ViewRect) callconv(abi.abi_callconv) abi.Result {
    return 0;
}
var test_view = abi.PlugView{ .vtable = &view_vtable };
var view_vtable: abi.PlugViewVTable = .{
    .query_interface = viewQuery,
    .add_ref = addRef,
    .release = release,
    .is_platform_type_supported = viewPlatform,
    .attached = viewAttached,
    .removed = viewResult,
    .on_wheel = viewWheel,
    .on_key_down = viewKey,
    .on_key_up = viewKey,
    .get_size = viewSize,
    .on_size = viewConstraint,
    .on_focus = viewFocus,
    .set_frame = viewFrame,
    .can_resize = viewResult,
    .check_size_constraint = viewConstraint,
};
fn createView(_: *anyopaque, name: [*:0]const u8) callconv(abi.abi_callconv) ?*anyopaque {
    if (!std.mem.eql(u8, std.mem.span(name), "editor")) return null;
    return &test_view;
}
var controller_vtable: abi.EditControllerVTable = .{
    .query_interface = controllerQuery,
    .add_ref = addRef,
    .release = release,
    .initialize = initialize,
    .terminate = terminate,
    .set_component_state = controllerSetState,
    .set_state = controllerSetState,
    .get_state = controllerGetState,
    .get_parameter_count = getParameterCount,
    .get_parameter_info = getParameterInfo,
    .get_param_string_by_value = getString,
    .get_param_value_by_string = valueFromString,
    .normalized_param_to_plain = identity,
    .plain_param_to_normalized = identity,
    .get_param_normalized = getNormalized,
    .set_param_normalized = setNormalized,
    .set_component_handler = setHandler,
    .create_view = createView,
};

export fn ModuleEntry(_: ?*anyopaque) callconv(abi.abi_callconv) bool {
    instrument = .{ .component = .{ .vtable = &component_vtable, .owner = &instrument }, .processor = .{ .vtable = &processor_vtable, .owner = &instrument }, .controller = .{ .vtable = &controller_vtable, .owner = &instrument }, .mapping = .{ .vtable = &mapping_vtable, .owner = &instrument }, .instrument = true, .channels = 2 };
    effect = .{ .component = .{ .vtable = &component_vtable, .owner = &effect }, .processor = .{ .vtable = &processor_vtable, .owner = &effect }, .controller = .{ .vtable = &controller_vtable, .owner = &effect }, .mapping = .{ .vtable = &mapping_vtable, .owner = &effect }, .instrument = false, .channels = 2 };
    mono_effect = .{ .component = .{ .vtable = &component_vtable, .owner = &mono_effect }, .processor = .{ .vtable = &processor_vtable, .owner = &mono_effect }, .controller = .{ .vtable = &controller_vtable, .owner = &mono_effect }, .mapping = .{ .vtable = &mapping_vtable, .owner = &mono_effect }, .instrument = false, .channels = 1 };
    return true;
}

export fn ModuleExit() callconv(abi.abi_callconv) bool {
    return true;
}

export fn InitDll() callconv(abi.abi_callconv) bool {
    return ModuleEntry(null);
}

export fn ExitDll() callconv(abi.abi_callconv) bool {
    return true;
}

export fn bundleEntry(_: ?*anyopaque) callconv(abi.abi_callconv) bool {
    return ModuleEntry(null);
}

export fn bundleExit() callconv(abi.abi_callconv) bool {
    return true;
}

export fn GetPluginFactory() callconv(abi.abi_callconv) ?*abi.PluginFactory {
    return @ptrCast(&factory);
}
