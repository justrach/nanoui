//! SVG case-adjustment and breakout guards for `HTMLFastPathParser`,
//! matching the tables and foreign-content rules in `tree_foreign.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tags = @import("tags.zig");
const perf = @import("../perf_rules.zig");

const svg_case_tags = std.StaticStringMap([]const u8).initComptime(.{
    .{ "altglyph", "altGlyph" },                     .{ "altglyphdef", "altGlyphDef" },
    .{ "altglyphitem", "altGlyphItem" },             .{ "animatecolor", "animateColor" },
    .{ "animatemotion", "animateMotion" },           .{ "animatetransform", "animateTransform" },
    .{ "clippath", "clipPath" },                     .{ "feblend", "feBlend" },
    .{ "fecolormatrix", "feColorMatrix" },           .{ "fecomponenttransfer", "feComponentTransfer" },
    .{ "fecomposite", "feComposite" },               .{ "feconvolvematrix", "feConvolveMatrix" },
    .{ "fediffuselighting", "feDiffuseLighting" },   .{ "fedisplacementmap", "feDisplacementMap" },
    .{ "fedistantlight", "feDistantLight" },         .{ "fedropshadow", "feDropShadow" },
    .{ "feflood", "feFlood" },                       .{ "fefunca", "feFuncA" },
    .{ "fefuncb", "feFuncB" },                       .{ "fefuncg", "feFuncG" },
    .{ "fefuncr", "feFuncR" },                       .{ "fegaussianblur", "feGaussianBlur" },
    .{ "feimage", "feImage" },                       .{ "femerge", "feMerge" },
    .{ "femergenode", "feMergeNode" },               .{ "femorphology", "feMorphology" },
    .{ "feoffset", "feOffset" },                     .{ "fepointlight", "fePointLight" },
    .{ "fespecularlighting", "feSpecularLighting" }, .{ "fespotlight", "feSpotLight" },
    .{ "fetile", "feTile" },                         .{ "feturbulence", "feTurbulence" },
    .{ "glyphref", "glyphRef" },                     .{ "lineargradient", "linearGradient" },
    .{ "radialgradient", "radialGradient" },         .{ "textpath", "textPath" },
});

const svg_plain_tags = std.StaticStringMap([]const u8).initComptime(.{
    .{ "svg", "svg" },           .{ "g", "g" },               .{ "path", "path" },
    .{ "circle", "circle" },     .{ "rect", "rect" },         .{ "line", "line" },
    .{ "polyline", "polyline" }, .{ "polygon", "polygon" },   .{ "ellipse", "ellipse" },
    .{ "text", "text" },         .{ "tspan", "tspan" },       .{ "defs", "defs" },
    .{ "use", "use" },           .{ "symbol", "symbol" },     .{ "stop", "stop" },
    .{ "mask", "mask" },         .{ "pattern", "pattern" },   .{ "filter", "filter" },
    .{ "marker", "marker" },     .{ "animate", "animate" },   .{ "set", "set" },
    .{ "switch", "switch" },     .{ "metadata", "metadata" }, .{ "mpath", "mpath" },
    .{ "a", "a" },               .{ "view", "view" },
});

pub const svg_attrs = std.StaticStringMap([]const u8).initComptime(.{
    .{ "attributename", "attributeName" },             .{ "attributetype", "attributeType" },
    .{ "basefrequency", "baseFrequency" },             .{ "baseprofile", "baseProfile" },
    .{ "calcmode", "calcMode" },                       .{ "clippathunits", "clipPathUnits" },
    .{ "diffuseconstant", "diffuseConstant" },         .{ "edgemode", "edgeMode" },
    .{ "filterunits", "filterUnits" },                 .{ "glyphref", "glyphRef" },
    .{ "gradienttransform", "gradientTransform" },     .{ "gradientunits", "gradientUnits" },
    .{ "kernelmatrix", "kernelMatrix" },               .{ "kernelunitlength", "kernelUnitLength" },
    .{ "keypoints", "keyPoints" },                     .{ "keysplines", "keySplines" },
    .{ "keytimes", "keyTimes" },                       .{ "lengthadjust", "lengthAdjust" },
    .{ "limitingconeangle", "limitingConeAngle" },     .{ "markerheight", "markerHeight" },
    .{ "markerunits", "markerUnits" },                 .{ "markerwidth", "markerWidth" },
    .{ "maskcontentunits", "maskContentUnits" },       .{ "maskunits", "maskUnits" },
    .{ "numoctaves", "numOctaves" },                   .{ "pathlength", "pathLength" },
    .{ "patterncontentunits", "patternContentUnits" }, .{ "patterntransform", "patternTransform" },
    .{ "patternunits", "patternUnits" },               .{ "pointsatx", "pointsAtX" },
    .{ "pointsaty", "pointsAtY" },                     .{ "pointsatz", "pointsAtZ" },
    .{ "preservealpha", "preserveAlpha" },             .{ "preserveaspectratio", "preserveAspectRatio" },
    .{ "primitiveunits", "primitiveUnits" },           .{ "refx", "refX" },
    .{ "refy", "refY" },                               .{ "repeatcount", "repeatCount" },
    .{ "repeatdur", "repeatDur" },                     .{ "requiredextensions", "requiredExtensions" },
    .{ "requiredfeatures", "requiredFeatures" },       .{ "specularconstant", "specularConstant" },
    .{ "specularexponent", "specularExponent" },       .{ "spreadmethod", "spreadMethod" },
    .{ "startoffset", "startOffset" },                 .{ "stddeviation", "stdDeviation" },
    .{ "stitchtiles", "stitchTiles" },                 .{ "surfacescale", "surfaceScale" },
    .{ "systemlanguage", "systemLanguage" },           .{ "tablevalues", "tableValues" },
    .{ "targetx", "targetX" },                         .{ "targety", "targetY" },
    .{ "textlength", "textLength" },                   .{ "viewbox", "viewBox" },
    .{ "viewtarget", "viewTarget" },                   .{ "xchannelselector", "xChannelSelector" },
    .{ "ychannelselector", "yChannelSelector" },       .{ "zoomandpan", "zoomAndPan" },
    .{ "xmlns", "xmlns" },                             .{ "fill", "fill" },
    .{ "stroke", "stroke" },                           .{ "stroke-width", "stroke-width" },
    .{ "stroke-linecap", "stroke-linecap" },           .{ "stroke-linejoin", "stroke-linejoin" },
    .{ "d", "d" },                                     .{ "cx", "cx" },
    .{ "cy", "cy" },                                   .{ "r", "r" },
    .{ "rx", "rx" },                                   .{ "ry", "ry" },
    .{ "x", "x" },                                     .{ "y", "y" },
    .{ "x1", "x1" },                                   .{ "y1", "y1" },
    .{ "x2", "x2" },                                   .{ "y2", "y2" },
    .{ "points", "points" },                           .{ "transform", "transform" },
    .{ "opacity", "opacity" },                         .{ "fill-rule", "fill-rule" },
    .{ "clip-rule", "clip-rule" },                     .{ "offset", "offset" },
    .{ "stop-color", "stop-color" },                   .{ "stop-opacity", "stop-opacity" },
    .{ "xlink:actuate", "xlink:actuate" },             .{ "xlink:arcrole", "xlink:arcrole" },
    .{ "xlink:href", "xlink:href" },                   .{ "xlink:role", "xlink:role" },
    .{ "xlink:show", "xlink:show" },                   .{ "xlink:title", "xlink:title" },
    .{ "xlink:type", "xlink:type" },                   .{ "xml:lang", "xml:lang" },
    .{ "xml:space", "xml:space" },                     .{ "xmlns:xlink", "xmlns:xlink" },
});

/// Returns true when a lowercase tag inside `<svg>` forces HTML breakout, HTML integration,
/// or resource/script handling that must use the full WHATWG builder.
pub fn mustBailChild(lower_name: []const u8) bool {
    const id = tags.htmlId(lower_name);
    if (tags.breaksForeign(id) or tags.breaksForeignName(lower_name)) return true;
    if (std.mem.eql(u8, lower_name, "font") or std.mem.eql(u8, lower_name, "foreignobject") or
        std.mem.eql(u8, lower_name, "desc") or std.mem.eql(u8, lower_name, "title") or
        std.mem.eql(u8, lower_name, "script") or std.mem.eql(u8, lower_name, "image")) return true;
    return perf.isResourceTag(lower_name);
}

/// Canonicalizes a lowercase SVG child tag name, or returns null if the full parser is required.
pub fn resolveChildTag(arena: Allocator, lower_name: []const u8) Allocator.Error!?[]const u8 {
    if (mustBailChild(lower_name)) return null;
    if (svg_case_tags.get(lower_name)) |s| return s;
    if (svg_plain_tags.get(lower_name)) |s| return s;
    return try arena.dupe(u8, lower_name);
}

/// Resolves an already-lowercased SVG close tag name without allocating.
pub fn resolveCloseTag(lower_name: []const u8) []const u8 {
    if (svg_case_tags.get(lower_name)) |s| return s;
    if (svg_plain_tags.get(lower_name)) |s| return s;
    return lower_name;
}
