package highlight

// Built-in starter language tables (#409):
// Odin, C, Rust, Go, Python, JavaScript, TypeScript, JSON, TOML, YAML, Shell,
// Markdown, and Diff.

@(private = "file")
ODIN_KEYWORDS := [?]string{
	"package", "import", "foreign", "when", "if", "else", "for", "switch",
	"case", "in", "not_in", "defer", "return", "break", "continue",
	"fallthrough", "proc", "struct", "union", "enum", "bit_set", "bit_field",
	"map", "dynamic", "distinct", "typeid", "using", "where", "or_else",
	"or_return", "or_break", "or_continue", "cast", "transmute", "auto_cast",
	"context", "matrix", "asm", "do", "no_broadcast",
}

@(private = "file")
ODIN_TYPES := [?]string{
	"bool", "b8", "b16", "b32", "b64",
	"int", "uint", "uintptr", "rawptr", "string", "cstring", "rune", "any",
	"i8", "i16", "i32", "i64", "i128",
	"u8", "u16", "u32", "u64", "u128",
	"f16", "f32", "f64",
	"complex32", "complex64", "complex128",
	"quaternion64", "quaternion128", "quaternion256",
	"byte", "Maybe",
}

@(private = "file")
ODIN_CONSTANTS := [?]string{
	"true", "false", "nil",
}

@(private = "file")
ODIN_BUILTINS := [?]string{
	"len", "cap", "size_of", "align_of", "offset_of", "type_of", "type_info_of",
	"make", "new", "delete", "free", "append", "reserve", "resize", "clear",
	"copy", "min", "max", "abs", "clamp", "panic", "assert", "ensure",
}

@(private = "file")
C_KEYWORDS := [?]string{
	"auto", "break", "case", "const", "continue", "default", "do", "else",
	"enum", "extern", "for", "goto", "if", "inline", "register", "restrict",
	"return", "sizeof", "static", "struct", "switch", "typedef", "union",
	"volatile", "while", "class", "namespace", "template", "typename", "public",
	"private", "protected", "virtual", "override", "final", "new", "delete",
	"try", "catch", "throw", "constexpr", "noexcept", "using",
}

@(private = "file")
C_TYPES := [?]string{
	"void", "char", "short", "int", "long", "float", "double", "signed",
	"unsigned", "bool", "size_t", "ssize_t", "ptrdiff_t", "intptr_t",
	"uintptr_t", "int8_t", "int16_t", "int32_t", "int64_t",
	"uint8_t", "uint16_t", "uint32_t", "uint64_t", "FILE",
}

@(private = "file")
C_CONSTANTS := [?]string{
	"true", "false", "NULL", "nullptr", "EOF", "stdin", "stdout", "stderr",
}

@(private = "file")
RUST_KEYWORDS := [?]string{
	"as", "async", "await", "break", "const", "continue", "crate", "dyn",
	"else", "enum", "extern", "fn", "for", "if", "impl", "in", "let", "loop",
	"match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self",
	"static", "struct", "super", "trait", "type", "unsafe", "use", "where",
	"while", "yield",
}

@(private = "file")
RUST_TYPES := [?]string{
	"bool", "char", "str", "String", "Vec", "Option", "Result", "Box", "Rc",
	"Arc", "HashMap", "BTreeMap", "Slice",
	"i8", "i16", "i32", "i64", "i128", "isize",
	"u8", "u16", "u32", "u64", "u128", "usize",
	"f32", "f64",
}

@(private = "file")
RUST_CONSTANTS := [?]string{
	"true", "false", "Some", "None", "Ok", "Err",
}

@(private = "file")
GO_KEYWORDS := [?]string{
	"break", "case", "chan", "const", "continue", "default", "defer", "else",
	"fallthrough", "for", "func", "go", "goto", "if", "import", "interface",
	"map", "package", "range", "return", "select", "struct", "switch", "type",
	"var",
}

@(private = "file")
GO_TYPES := [?]string{
	"any", "bool", "byte", "comparable", "complex64", "complex128", "error",
	"float32", "float64", "int", "int8", "int16", "int32", "int64", "rune",
	"string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr",
}

@(private = "file")
GO_CONSTANTS := [?]string{
	"true", "false", "nil", "iota",
}

@(private = "file")
GO_BUILTINS := [?]string{
	"append", "cap", "clear", "close", "complex", "copy", "delete", "imag",
	"len", "make", "max", "min", "new", "panic", "print", "println", "real",
	"recover",
}

@(private = "file")
PYTHON_KEYWORDS := [?]string{
	"and", "as", "assert", "async", "await", "break", "class", "continue",
	"def", "del", "elif", "else", "except", "finally", "for", "from", "global",
	"if", "import", "in", "is", "lambda", "match", "nonlocal", "not", "or",
	"pass", "raise", "return", "try", "while", "with", "yield", "case",
}

@(private = "file")
PYTHON_TYPES := [?]string{
	"int", "float", "str", "bool", "bytes", "bytearray", "list", "tuple",
	"dict", "set", "frozenset", "object", "type", "complex", "range",
}

@(private = "file")
PYTHON_CONSTANTS := [?]string{
	"True", "False", "None", "Ellipsis", "NotImplemented",
}

@(private = "file")
PYTHON_BUILTINS := [?]string{
	"print", "len", "enumerate", "zip", "map", "filter", "sorted", "reversed",
	"sum", "min", "max", "abs", "any", "all", "isinstance", "issubclass",
	"open", "super", "repr", "id", "hash", "dir", "vars", "getattr", "setattr",
}

@(private = "file")
JS_KEYWORDS := [?]string{
	"async", "await", "break", "case", "catch", "class", "const", "continue",
	"debugger", "default", "delete", "do", "else", "export", "extends",
	"finally", "for", "from", "function", "if", "import", "in", "instanceof",
	"let", "new", "of", "return", "static", "super", "switch", "this", "throw",
	"try", "typeof", "var", "void", "while", "with", "yield",
}

@(private = "file")
JS_CONSTANTS := [?]string{
	"true", "false", "null", "undefined", "NaN", "Infinity",
}

@(private = "file")
JS_TYPES := [?]string{
	"Array", "Object", "String", "Number", "Boolean", "Symbol", "BigInt",
	"Map", "Set", "Promise", "Error", "RegExp", "Date", "JSON", "Math",
}

@(private = "file")
TS_KEYWORDS := [?]string{
	"abstract", "as", "async", "await", "break", "case", "catch", "class",
	"const", "continue", "debugger", "declare", "default", "delete", "do",
	"else", "enum", "export", "extends", "finally", "for", "from", "function",
	"if", "implements", "import", "in", "infer", "instanceof", "interface",
	"is", "keyof", "let", "module", "namespace", "new", "of", "override",
	"private", "protected", "public", "readonly", "return", "satisfies",
	"static", "super", "switch", "this", "throw", "try", "type", "typeof",
	"var", "void", "while", "with", "yield",
}

@(private = "file")
TS_TYPES := [?]string{
	"any", "unknown", "never", "string", "number", "boolean", "bigint",
	"symbol", "object", "void", "Array", "Record", "Partial", "Required",
	"Readonly", "Pick", "Omit", "Map", "Set", "Promise", "Error",
}

@(private = "file")
SHELL_KEYWORDS := [?]string{
	"if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while",
	"until", "case", "esac", "function", "select", "time", "coproc", "local",
	"export", "readonly", "return", "break", "continue", "exit", "trap",
	"set", "unset", "shift", "source",
}

@(private = "file")
SHELL_BUILTINS := [?]string{
	"echo", "printf", "cd", "pwd", "ls", "cp", "mv", "rm", "mkdir", "rmdir",
	"cat", "grep", "sed", "awk", "find", "xargs", "test", "read", "eval",
	"exec", "cd", "git", "python3", "curl", "tar", "mktemp", "chmod",
}

@(private = "file")
SHELL_CONSTANTS := [?]string{
	"true", "false",
}

@(private = "file")
ODIN_ALIASES := [?]string{"odin"}
@(private = "file")
C_ALIASES := [?]string{"h", "cpp", "c++", "cc", "cxx", "hpp"}
@(private = "file")
RUST_ALIASES := [?]string{"rs"}
@(private = "file")
GO_ALIASES := [?]string{"golang"}
@(private = "file")
PYTHON_ALIASES := [?]string{"py", "py3"}
@(private = "file")
JS_ALIASES := [?]string{"js", "jsx", "mjs", "cjs"}
@(private = "file")
TS_ALIASES := [?]string{"ts", "tsx", "mts", "cts"}
@(private = "file")
JSON_ALIASES := [?]string{"jsonc"}
@(private = "file")
YAML_ALIASES := [?]string{"yml"}
@(private = "file")
SHELL_ALIASES := [?]string{"sh", "bash", "zsh"}
@(private = "file")
MARKDOWN_ALIASES := [?]string{"md"}
@(private = "file")
DIFF_ALIASES := [?]string{"patch", "udiff"}

BUILTIN_LANGUAGES := [?]Language{
	{
		name                  = "odin",
		aliases               = ODIN_ALIASES[:],
		profile               = .Generic,
		line_comment          = "//",
		block_comment_open    = "/*",
		block_comment_close   = "*/",
		nested_block_comments = true,
		strings               = {.Double_Quoted, .Single_Quoted, .Backtick_Multiline},
		attribute_prefix      = '@',
		directive_prefix      = '#',
		keywords              = ODIN_KEYWORDS[:],
		types                 = ODIN_TYPES[:],
		constants             = ODIN_CONSTANTS[:],
		builtins              = ODIN_BUILTINS[:],
	},
	{
		name                  = "c",
		aliases               = C_ALIASES[:],
		profile               = .Generic,
		line_comment          = "//",
		block_comment_open    = "/*",
		block_comment_close   = "*/",
		nested_block_comments = false,
		strings               = {.Double_Quoted, .Single_Quoted},
		attribute_prefix      = '#',
		keywords              = C_KEYWORDS[:],
		types                 = C_TYPES[:],
		constants             = C_CONSTANTS[:],
	},
	{
		name                  = "rust",
		aliases               = RUST_ALIASES[:],
		profile               = .Generic,
		line_comment          = "//",
		block_comment_open    = "/*",
		block_comment_close   = "*/",
		nested_block_comments = true,
		strings               = {.Double_Quoted, .Single_Quoted, .Rust_Raw, .Rust_Lifetimes},
		attribute_prefix      = '#',
		keywords              = RUST_KEYWORDS[:],
		types                 = RUST_TYPES[:],
		constants             = RUST_CONSTANTS[:],
	},
	{
		name                  = "go",
		aliases               = GO_ALIASES[:],
		profile               = .Generic,
		line_comment          = "//",
		block_comment_open    = "/*",
		block_comment_close   = "*/",
		nested_block_comments = false,
		strings               = {.Double_Quoted, .Single_Quoted, .Backtick_Multiline},
		keywords              = GO_KEYWORDS[:],
		types                 = GO_TYPES[:],
		constants             = GO_CONSTANTS[:],
		builtins              = GO_BUILTINS[:],
	},
	{
		name             = "python",
		aliases          = PYTHON_ALIASES[:],
		profile          = .Generic,
		line_comment     = "#",
		strings          = {.Double_Quoted, .Single_Quoted, .Triple_Double, .Triple_Single, .Python_Prefixes},
		attribute_prefix = '@',
		keywords         = PYTHON_KEYWORDS[:],
		types            = PYTHON_TYPES[:],
		constants        = PYTHON_CONSTANTS[:],
		builtins         = PYTHON_BUILTINS[:],
	},
	{
		name                  = "javascript",
		aliases               = JS_ALIASES[:],
		profile               = .Generic,
		line_comment          = "//",
		block_comment_open    = "/*",
		block_comment_close   = "*/",
		nested_block_comments = false,
		strings               = {.Double_Quoted, .Single_Quoted, .Backtick_Multiline, .Backtick_Escaped},
		keywords              = JS_KEYWORDS[:],
		types                 = JS_TYPES[:],
		constants             = JS_CONSTANTS[:],
	},
	{
		name                  = "typescript",
		aliases               = TS_ALIASES[:],
		profile               = .Generic,
		line_comment          = "//",
		block_comment_open    = "/*",
		block_comment_close   = "*/",
		nested_block_comments = false,
		strings               = {.Double_Quoted, .Single_Quoted, .Backtick_Multiline, .Backtick_Escaped},
		attribute_prefix      = '@',
		keywords              = TS_KEYWORDS[:],
		types                 = TS_TYPES[:],
		constants             = JS_CONSTANTS[:],
	},
	{
		name    = "json",
		aliases = JSON_ALIASES[:],
		profile = .JSON,
	},
	{
		name    = "toml",
		profile = .TOML,
	},
	{
		name    = "yaml",
		aliases = YAML_ALIASES[:],
		profile = .YAML,
	},
	{
		name      = "shell",
		aliases   = SHELL_ALIASES[:],
		profile   = .Shell,
		keywords  = SHELL_KEYWORDS[:],
		builtins  = SHELL_BUILTINS[:],
		constants = SHELL_CONSTANTS[:],
	},
	{
		name    = "markdown",
		aliases = MARKDOWN_ALIASES[:],
		profile = .Markdown,
	},
	{
		name    = "diff",
		aliases = DIFF_ALIASES[:],
		profile = .Diff,
	},
}
