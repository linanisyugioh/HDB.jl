module HDB
using Dates
using StringEncodings
using CBinding
using Pkg.Artifacts
using FinancialStruct
using FinancialStruct: HRetCode, HFileAccFlag, HFieldType, HFieldEncodeOp, HFieldFlag,
    HClientCreateFileOption, HClientReadTaskOption, HRingFlushMode, HRingReadStartMode,
    HRingReadLossPolicy, HClientReadItemsFlag
using FinancialStruct: type_tuple, ctype_tuple
using FinancialStruct: HDataField, HDataType, HDataItem, HCodeInfo, HDataFrame
using FinancialStruct: HDB_MAX_SYMBOL_SIZE, HDB_MAX_CLIENT_FILE_READ_SIZE,
    HDB_MAX_CLIENT_FILE_WRITE_SIZE

# 对应 HDB_SDK 发布包版本 (hdb_types.h: HDB_VERSION_STR = "3.0.1")
const HDB_SDK_VERSION = "20260812.1.0"
const HDB_API_VERSION = v"3.0.1"

# 使用 Artifacts 动态加载库文件
function __init__()
    # 确保 artifact 可用
    lib_dir = artifact"hdb_library"

    # 根据平台设置库路径
    global lib, clientlib
    if Sys.iswindows()
        lib = joinpath(lib_dir, "hdb.dll")
        clientlib = joinpath(lib_dir, "hdbclient.dll")
    elseif Sys.islinux()
        lib = joinpath(lib_dir, "libhdb.so")
        clientlib = joinpath(lib_dir, "libhdbclient.so")
    end

    # 验证库文件是否存在
    if !isfile(lib) || !isfile(clientlib)
        @error "HDB library files not found. Please make sure the package is installed correctly."
    end
end

# CBinding 编译上下文不在预编译时创建（否则下游包预编译期间加载 HDB 会报
# "Evaluation into the closed module HDB"），而是在首次调用 generate_cstruct 时
# 于运行时惰性创建，并注入 <stdint.h> 供生成的 c"..." 绑定使用。
const _CTX_INIT_DONE = Ref(false)
function _ensure_c_context()
    _CTX_INIT_DONE[] && return nothing
    if CBinding.getcontext(@__MODULE__) === nothing
        # 注意：必须分两次 eval。宏在整块执行前统一展开，若放在同一块里
        # @c_str 会在 @c_cmd 建立上下文之前展开而报 "Compiler context not created"。
        Core.eval(@__MODULE__, :(CBinding.@c_cmd ""))
        Core.eval(@__MODULE__, :(CBinding.@c_str "#include <stdint.h>"))
    end
    _CTX_INIT_DONE[] = true
    return nothing
end

# ---------------------------------------------------------------------------
# 内部工具
# ---------------------------------------------------------------------------

# C 接口中 const char* 可为空指针的参数：nothing 传 C_NULL
_cstr(s::Nothing) = Ptr{UInt8}(C_NULL)
_cstr(s::AbstractString) = s

# 代码列表/类型列表：支持 String 或 Vector/Tuple{String}
_joinlist(s::AbstractString) = s
_joinlist(s::Union{AbstractVector{<:AbstractString},Tuple{Vararg{AbstractString}}}) = join(s, ",")

# 读取 C 侧返回的 const char*（可能为空）
_unsafe_str(p::Ptr{UInt8}) = p == C_NULL ? "" : unsafe_string(p)

"""
    retcode_name(code::Integer)::String
 * 将接口返回的错误码转换为 HRetCode 名称，未知错误码返回 "Unknown(code)"。
"""
function retcode_name(code::Integer)::String
    for c in instances(HRetCode)
        # CBinding 枚举的 string() 形如 c"HRetCode_OK"，这里只取宏名
        Int(c) == code && return String(match(r"^c\"(.*)\"$", string(c)).captures[1])
    end
    return "Unknown($code)"
end
export retcode_name

"""
    hdb_open_db(folder::String)::UInt64
 * 打开HDB数据库。
 *
 * @param folder        HDB数据库根目录
 *                      支持配置多个文件夹，不同文件夹之间用竖线(|)分隔
 *                      注意，创建文件时，新文件始终位于第一个文件夹下
 *
 * @return              成功返回数据库句柄，失败返回0
"""
function hdb_open_db(folder::String)::UInt64
    ccall((:hdb_open_db, lib), UInt64, (Cstring,), folder)
end
export hdb_open_db

"""
    hdb_close_db(db_id::UInt64)::Int32
 * 关闭HDB数据库。
 *
 * @param db_id         数据库句柄
 *
 * @return              成功返回0，失败返回错误码
"""
function hdb_close_db(db_id::UInt64)::Int32
    ccall((:hdb_close_db, lib), Cint, (UInt64,), db_id)
end
export hdb_close_db

"""
    hdb_create_file(db_id::UInt64, path::String, ci_type::Union{HDataType,Nothing},
                    data_types::Vector{HDataType}, packet_size::Integer = 128*1024;
                    compress::Bool = false)::UInt64
 * 创建给定路径的HDB文件。
 *
 * @param db_id         数据库句柄
 * @param path          文件路径，即相对于根目录的文件相对路径（不带扩展名）
 * @param ci_type       代码信息数据类型定义，若无可传 nothing
 * @param data_types    数据类型定义数组。输入的HDataType中的data_size字段
 *                      可不填，接口库中将根据每个字段的长度计算总的数据类型长度。
 * @param packet_size   数据文件中数据块大小，默认为128K。
 * @param compress      是否压缩，默认 false
 *
 * @return              成功返回HDB文件句柄，失败返回0
"""
function hdb_create_file(db_id::UInt64, path::String, ci_type::Union{HDataType,Nothing},
                         data_types::Vector{HDataType}, packet_size::Integer = 128 * 1024;
                         compress::Bool = false)::UInt64
    type_num = length(data_types)
    if ci_type === nothing
        return ccall((:hdb_create_file, lib), UInt64,
            (UInt64, Cstring, Ptr{HDataType}, Ptr{HDataType}, Cint, Cint, Bool),
            db_id, path, C_NULL, data_types, type_num, packet_size, compress)
    end
    ci_type_r = Ref{HDataType}(ci_type)
    ccall((:hdb_create_file, lib), UInt64,
        (UInt64, Cstring, Ptr{HDataType}, Ptr{HDataType}, Cint, Cint, Bool),
        db_id, path, ci_type_r, data_types, type_num, packet_size, compress)
end
export hdb_create_file

"""
    hdb_open_file(db_id::UInt64, path::String, flags::Integer, len::Integer=20)::Tuple{
                  UInt64,Cint,Base.RefValue{HDataType},Vector{HDataType}}
 * 打开给定路径的HDB文件。
 *
 * @param db_id         数据库句柄
 * @param path          文件路径，即相对于根目录的文件相对路径（不带扩展名）
 * @param flags         HFileAcc_ReadOnly(0)：只读，HFileAcc_ReadWrite(1)：读写
 * @param len           数据类型定义数组容量。
 *                      若比文件中数据类型数量小，接口返回HRetCode_NotEnoughMemory，
 *                      本函数会自动按所需数量重新分配后再次打开。
 *
 * @return fileid       成功返回HDB文件句柄，失败返回0
 * @return type_num     数据类型数量（data_types 中前 type_num 个有效）
 * @return ci_type      代码信息数据类型定义
 * @return data_types   数据类型定义数组
"""
function hdb_open_file(db_id::UInt64, path::String, flags::Integer,
                       len::Integer = 20)::Tuple{UInt64,Cint,Base.RefValue{HDataType},Vector{HDataType}}
    ci_type_r = Ref{HDataType}()
    data_types = Vector{HDataType}(undef, len)
    type_num_r = Ref{Cint}(len)
    fileid = ccall((:hdb_open_file, lib), UInt64,
        (UInt64, Cstring, Cint, Ptr{HDataType}, Ptr{HDataType}, Ptr{Cint}),
        db_id, path, flags, ci_type_r, data_types, type_num_r)
    # 容量不足时接口返回HRetCode_NotEnoughMemory(-9)且不写回count，需要自行扩大容量重试
    if fileid == 0 && hdb_last_error() == Int32(FinancialStruct.HRetCode_NotEnoughMemory)
        return hdb_open_file(db_id, path, flags, max(len, 1) * 2)
    end
    return fileid, type_num_r[], ci_type_r, data_types
end
export hdb_open_file

"""
    hdb_close_file(file_id::UInt64)::Cint
 * 关闭HDB文件。
 *
 * @return              成功返回0，失败返回错误码
"""
function hdb_close_file(file_id::UInt64)::Cint
    ccall((:hdb_close_file, lib), Cint, (UInt64,), file_id)
end
export hdb_close_file

function convert_chararray_to_string(field_name::Union{Tuple{Vararg{Integer}},AbstractVector{<:Integer}}, code::String = "")
    index = findfirst(isequal(0), field_name)
    if isnothing(index)
        key = collect(UInt8, reinterpret.(UInt8, collect(field_name)))
    elseif index > 1
        key = collect(UInt8, reinterpret.(UInt8, collect(field_name[1:index-1])))
    else
        return ""
    end
    if 0 == length(code)
        try
            decode(key, "gbk")
        catch e
            decode(key, "utf-8")
        end
    else
        decode(key, code)
    end
end
# CBinding.Carray（char[N]）走同一个解码逻辑
convert_chararray_to_string(field_name::CBinding.Carray, code::String = "") =
    convert_chararray_to_string(collect(Int, field_name), code)
export convert_chararray_to_string

"""
    str_to_carray_memcpy(s::AbstractString, ::Val{N})::CBinding.Carray{Cchar,N}
 * 把字符串拷贝进定长 char[N]（Carray），不足部分补 0。用于构造 HDataItem.symbol、
 * HCodeInfo.symbol、HDataField.field_name、HDataType.type 等字段。
"""
function str_to_carray_memcpy(s::AbstractString, ::Val{N}) where {N}
    str = String(s)
    ref = Libc.malloc(Carray{Cchar,N}())
    try
        GC.@preserve str ref begin
            len = min(ncodeunits(str), N)
            unsafe_copyto!(
                Ptr{UInt8}(Base.unsafe_convert(Ptr{Carray{Cchar,N}}, ref)),
                pointer(str),
                len
            )
        end
        return ref[]
    finally
        Libc.free(ref)
    end
end
export str_to_carray_memcpy

"""
    carray_bytes(c::CBinding.Carray)::Vector{UInt8}
 * 把定长 char[N] 按字节取出（用于 NUL 截断/解码）。
"""
carray_bytes(c::CBinding.Carray) = UInt8.(collect(c))
export carray_bytes

"""
    carray_to_string(c::CBinding.Carray, code::String="")::String
 * 把 char[N] 按首个 '\\0' 截断后转成字符串；code 为空时先按 GBK 再按 UTF-8 解码。
"""
function carray_to_string(c::CBinding.Carray, code::String = "")
    bytes = carray_bytes(c)
    idx = findfirst(iszero, bytes)
    idx === nothing || (bytes = bytes[1:idx-1])
    isempty(bytes) && return ""
    if isempty(code)
        try
            return decode(bytes, "gbk")
        catch e
            return decode(bytes, "utf-8")
        end
    end
    return decode(bytes, code)
end
export carray_to_string

# 读取定长 char[] 中的名称（遇到首个 \0 截止，不假设一定以 \0 结尾）
function _fixed_name(chars)::String
    bytes = UInt8.(reinterpret.(UInt8, collect(chars)))
    idx = findfirst(iszero, bytes)
    return String(idx === nothing ? bytes : bytes[1:idx-1])
end

"""
    hdb_type_name(t::HDataType)::String
 * 返回数据类型名。
"""
hdb_type_name(t::HDataType)::String = _fixed_name(t.type)
"""
    hdb_field_name(f::HDataField)::String
 * 返回字段名。
"""
hdb_field_name(f::HDataField)::String = _fixed_name(f.field_name)
export hdb_type_name, hdb_field_name

# 根据一个HDataType生成C结构体定义字符串
function _cstruct_define(md_type::HDataType, indent::String = "")
    type_name = hdb_type_name(md_type)
    s = string("typedef struct t_", type_name, "_HDB{\n")
    for i = 1:md_type.field_count
        field = md_type.fields[i]
        field_name = hdb_field_name(field)
        field_type = type_tuple[field.field_type+1]
        cfield_type = ctype_tuple[field.field_type+1]
        lenfield = div(field.field_size, sizeof(field_type))
        if lenfield > 1
            s = string(s, indent, cfield_type, " ", field_name, "[", lenfield, "];\n")
        else
            s = string(s, indent, cfield_type, " ", field_name, ";\n")
        end
    end
    s = string(s, "}", type_name, "_HDB;\n")
    return type_name, s
end

"""
    generate_cstruct(data_types::Vector{HDataType}, len::Integer)::Tuple{Vararg{DataType}}
 * 根据数据类型定义数组生成各种数据类型
 *
 * @param data_types         数据类型定义数组
 * @param len                数据类型定义数组的有效长度
 *
 * @return date_types_tuple  返回类型变量组成的元组，顺序与data_types一致
"""
function generate_cstruct(data_types::Vector{HDataType}, len::Integer)::Tuple{Vararg{DataType}}
    _ensure_c_context()
    md_type_vector = Vector{DataType}(undef, len)
    structdefine = "begin\nc\";\n#pragma pack(push, 1)\n"
    type_names = String[]
    for j = 1:len
        type_name, s = _cstruct_define(data_types[j])
        structdefine = string(structdefine, s)
        push!(type_names, type_name)
    end
    structdefine = string(structdefine, "#pragma pack(pop)\"\nend")
    #"生成定义结构体的表达式
    eval(Meta.parse(structdefine))
    for k = 1:len
        type_name = type_names[k]
        struct_rename = string(type_name, " = c\"struct t_", type_name, "_HDB\"")
        md_type_vector[k] = eval(Meta.parse(struct_rename))
    end
    return tuple(md_type_vector...)
end

"""
    generate_cstruct(data_type::HDataType)::DataType
 * 根据数据类型定义生成数据类型
 *
 * @param data_type         数据类型定义
 *
 * @return                  返回生成的数据类型
"""
function generate_cstruct(data_type::HDataType)
    _ensure_c_context()
    type_name, s = _cstruct_define(data_type)
    structdefine = string("begin\nc\";\n#pragma pack(push, 1)\n", s,
        "#pragma pack(pop)\"\n", type_name, " = c\"struct t_", type_name, "_HDB\"\nend")
    #"生成定义结构体的表达式
    eval(Meta.parse(structdefine))
end

"""
    generate_cstruct(md_types::Vector{HDataType}, len::Integer, file::String, vname::String)::Cvoid
 * 根据数据类型定义数组生成各种数据类型的定义文件
 *
 * @param data_types         数据类型定义数组
 * @param len                数据类型定义数组的有效长度
 * @param file               生成的数据类型定义数组的文件名
 * @param vname              定义的数据类型变量元组的名字
"""
function generate_cstruct(data_types::Vector{HDataType}, len::Integer, file::String, vname::String)::Cvoid
    structdefine = "c\";\n#pragma pack(push, 1)\n"
    type_names = String[]
    for j = 1:len
        type_name, s = _cstruct_define(data_types[j], "   ")
        structdefine = string(structdefine, s, "\n")
        push!(type_names, type_name)
    end
    structdefine = string(structdefine, "#pragma pack(pop)\"\n")
    #"将所定义的结构体类型都放在一个叫做vname的元组里面
    vname = string(vname, " = (")
    for type_name in type_names
        structdefine = string(structdefine, type_name, " = c\"struct t_", type_name, "_HDB\"\n")
        vname = string(vname, type_name, ", ")
    end
    vname = string(vname, ")\n")
    structdefine = string(structdefine, vname)
    open(file, "w") do io
        write(io, structdefine)
    end
    nothing
end
export generate_cstruct

"""
    parse_data(itemdata::HDataItem, structs_tuple::Tuple)
 * 根据数据类型元组中的类型来解析数据
 *
 * @param itemdata           数据记录
 * @param structs_tuple      数据类型元组，其中的数据类型与itemdata中的type_id一一对应
 *
 * @return res               返回对应的数据
"""
function parse_data(itemdata::HDataItem, structs_tuple::Tuple)
    struct_type = structs_tuple[itemdata.type_id+1]
    return parse_data(itemdata, struct_type)
end

"""
    parse_data(itemdata::Union{HDataItem,HCodeInfo}, struct_type::DataType)
 * 根据数据类型来解析HDataItem/HCodeInfo中的数据
"""
function parse_data(itemdata::Union{HDataItem,HCodeInfo}, struct_type::DataType)
    p = Ptr{UInt8}(itemdata.data)   # Cptr{...} -> Ptr{UInt8}
    p == C_NULL && throw(ArgumentError("data pointer is NULL"))
    return unsafe_load(Ptr{struct_type}(p))
end

"""
    parse_data(itemdata::Ptr{UInt8}, struct_type::DataType)
 * 根据数据类型来解析数据指针
"""
function parse_data(itemdata::Ptr{UInt8}, struct_type::DataType)
    return unsafe_load(CBinding.Cptr{struct_type}(itemdata))
end
export parse_data

"""
    parse_datetime(item::HDataItem)
 * 根据数据记录来解析数据的localtime
 *
 * @return datet             返回对应的日期，如:20250318
 *         timet             返回对应的时间(HHMMSSsss)，如:163201500
"""
function parse_datetime(item::HDataItem)
    datet = parse(Int32, Libc.strftime("%Y%m%d", item.local_time / 1000))
    timet = parse(Int32, Libc.strftime("%H%M%S", item.local_time / 1000)) * 1000 + rem(item.local_time, 1000)
    return datet, timet
end
export parse_datetime

"""
    parse_symbol(item::Union{HDataItem,HCodeInfo})::String
 * 解析单条记录的标的代码
"""
parse_symbol(item::Union{HDataItem,HCodeInfo})::String = _fixed_name(item.symbol)
export parse_symbol

"""
    parse_symbols(items::Union{Vector{HCodeInfo},Vector{HDataItem}})::Vector{String}
 * 根据CodeInfo/数据记录列表解析标的代码
"""
parse_symbols(items::Union{Vector{HCodeInfo},Vector{HDataItem}})::Vector{String} = parse_symbol.(items)
export parse_symbols

"""
    hdb_write_codes(file_id::UInt64, codes::Vector{HCodeInfo})::Cint
 * 向HDB文件中写入代码信息。同一只代码支持多次提交，最近一次提交将覆盖之前提交的代码信息。
 * 写入时仅需填充symbol及data字段，若不存在自定义代码基本信息，data字段也可填为空指针。
 *
 * @return              成功返回0，失败返回错误码
"""
function hdb_write_codes(file_id::UInt64, codes::Vector{HCodeInfo})::Cint
    ccall((:hdb_write_codes, lib), Cint, (UInt64, Ptr{HCodeInfo}, Cint), file_id, codes, length(codes))
end
export hdb_write_codes

"""
    hdb_write_codelist(file_id::UInt64, cl_name::String, symbol_list)::Cint
 * 向HDB文件中写入一个代码列表。集合中的代码必须为文件中已存在的代码。
 *
 * @param symbol_list   逗号分隔的字符串，或者 Vector/Tuple{String}
 *
 * @return              成功返回0，失败返回错误码
"""
function hdb_write_codelist(file_id::UInt64, cl_name::String, symbol_list)::Cint
    ccall((:hdb_write_codelist, lib), Cint, (UInt64, Cstring, Cstring), file_id, cl_name, _joinlist(symbol_list))
end
export hdb_write_codelist

"""
    hdb_read_codetable(file_id::UInt64, cl_name::String="")::Vector{HCodeInfo}
 * 读取代码表。
 *
 * @param cl_name       代码列表名称。为空字符串时读取全市场所有代码信息。
 *
 * @return codes        代码信息数组，失败返回空。
"""
function hdb_read_codetable(file_id::UInt64, cl_name::String = "")::Vector{HCodeInfo}
    count_r = Ref{Cint}(0)
    errcode = ccall((:hdb_read_codetable, lib), Cint, (UInt64, Cstring, Ptr{HCodeInfo}, Ptr{Cint}),
        file_id, cl_name, C_NULL, count_r)
    if 0 == errcode
        codes = Vector{HCodeInfo}(undef, Int(count_r[]))
        errcode = ccall((:hdb_read_codetable, lib), Cint, (UInt64, Cstring, Ptr{HCodeInfo}, Ptr{Cint}),
            file_id, cl_name, codes, count_r)
        if 0 == errcode
            return codes[1:count_r[]]
        end
    end
    return HCodeInfo[]
end
export hdb_read_codetable

"""
    hdb_read_codeinfo(file_id::UInt64, symbol::String)::Union{HCodeInfo,Nothing}
 * 读取指定代码的代码信息，失败返回nothing。
"""
function hdb_read_codeinfo(file_id::UInt64, symbol::String)
    codeinfo = Ref{HCodeInfo}()
    errcode = ccall((:hdb_read_codeinfo, lib), Cint, (UInt64, Cstring, Ptr{HCodeInfo}), file_id, symbol, codeinfo)
    return errcode == 0 ? codeinfo[] : nothing
end
export hdb_read_codeinfo

"""
    hdb_read_all_codelists(file_id::UInt64)::Vector{String}
 * 从HDB文件读取所有之前写入的代码列表名称，失败返回空数组。
"""
function hdb_read_all_codelists(file_id::UInt64)::Vector{String}
    count_r = Ref{Cint}(0)
    errcode = ccall((:hdb_read_all_codelists, lib), Cint, (UInt64, Ptr{Ptr{UInt8}}, Ptr{Cint}), file_id, C_NULL, count_r)
    if 0 == errcode
        cl_name = Vector{Ptr{UInt8}}(undef, Int(count_r[]))
        errcode = ccall((:hdb_read_all_codelists, lib), Cint, (UInt64, Ptr{Ptr{UInt8}}, Ptr{Cint}), file_id, cl_name, count_r)
        if 0 == errcode
            return _unsafe_str.(cl_name[1:count_r[]])
        end
    end
    return String[]
end
export hdb_read_all_codelists

"""
    hdb_write_items(file_id::UInt64, items::Vector{HDataItem})::Cint
 * 向HDB文件写入数据记录。HDataItem中的index及time_point_seq_no字段可不填写。
 *
 * @return              成功返回0，失败返回错误码
"""
function hdb_write_items(file_id::UInt64, items::Vector{HDataItem})::Cint
    ccall((:hdb_write_items, lib), Cint, (UInt64, Ptr{HDataItem}, Cint), file_id, items, length(items))
end
# 兼容旧签名（cnt 参数被忽略，按 items 长度写入）
hdb_write_items(file_id::UInt64, items::Vector{HDataItem}, cnt::Integer)::Cint = hdb_write_items(file_id, items)
export hdb_write_items

"""
    hdb_remove_items(file_id::UInt64, symbol_list, type_list)::Cint
 * 从HDB文件删除给定代码的指定数据类型的所有数据记录。
 *
 * @param symbol_list   逗号分隔字符串或 Vector/Tuple{String}
 * @param type_list     逗号分隔字符串或 Vector/Tuple{String}，为空时删除所有数据类型的数据记录
 *
 * @return              成功返回0，失败返回错误码
"""
function hdb_remove_items(file_id::UInt64, symbol_list, type_list)::Cint
    ccall((:hdb_remove_items, lib), Cint, (UInt64, Cstring, Cstring), file_id, _joinlist(symbol_list), _joinlist(type_list))
end
export hdb_remove_items

"""
    hdb_open_read_task(file_id::UInt64, symbol_list, type_list;
        begin_date=0, begin_time=0, end_date=0, end_time=0,
        offset=0, thread_num=4, item_list=nothing)::UInt64
 * 开启数据读取任务。
 *
 * @param symbol_list   代码列表(逗号分隔字符串或 Vector/Tuple{String})。
 *                      为空字符串时读取所有代码的数据；配置为 代码列表.* 时读取该代码列表中所有代码的数据
 * @param type_list     数据类型名列表(逗号分隔字符串或 Vector/Tuple{String})。为空时读取所有数据类型。
 * @param begin_date    开始日期(YYYYmmdd)
 * @param begin_time    开始时间(HHMMSSsss)
 * @param end_date      结束日期(YYYYmmdd)，配置为0时不限制结束时间
 * @param end_time      结束时间(HHMMSSsss)，包含该时间点
 * @param offset        =0 从头读取；>0 跳过offset条；<0 返回每个代码每个类型的最后|offset|条
 * @param thread_num    数据读取线程数量，默认4
 * @param item_list     读取条目列表(格式 代码.数据类型名，逗号分隔或 Vector)。非空时忽略symbol_list和type_list
 *
 * @return              成功返回HDB数据读取任务句柄，失败返回0
"""
function hdb_open_read_task(file_id::UInt64, symbol_list, type_list;
        begin_date::Integer = 0, begin_time::Integer = 0, end_date::Integer = 0, end_time::Integer = 0,
        offset::Integer = 0, thread_num::Integer = 4, item_list = nothing)::UInt64
    items = item_list === nothing ? nothing : _joinlist(item_list)
    ccall((:hdb_open_read_task, lib), UInt64,
        (UInt64, Cint, Cint, Cint, Cint, Cstring, Cstring, Int64, Cint, Ptr{UInt8}),
        file_id, begin_date, begin_time, end_date, end_time,
        _joinlist(symbol_list), _joinlist(type_list), offset, thread_num, _cstr(items))
end
export hdb_open_read_task

"""
    hdb_read_items(task_id::UInt64, len::Integer)::Vector{HDataItem}
 * 从已打开的数据读取任务依次读取最多len条数据记录。系统保证返回的数据记录严格时序递增。
 * 无数据或失败返回空数组（可用 hdb_last_error() 获取错误码，读完时为 HRetCode_EOF）。
 *
 * 注意：返回记录中的data指针指向接口库内部缓存，仅在下一次读取/关闭任务前有效，
 *       需在此之前用 parse_data 解析拷贝。
"""
function hdb_read_items(task_id::UInt64, len::Integer)::Vector{HDataItem}
    count_r = Ref{Cint}(len)
    items = Vector{HDataItem}(undef, len)
    errcode = ccall((:hdb_read_items, lib), Cint, (UInt64, Ptr{HDataItem}, Ptr{Cint}), task_id, items, count_r)
    if errcode == 0 && count_r[] > 0
        return items[1:count_r[]]
    end
    return HDataItem[]
end
export hdb_read_items

"""
    hdb_close_read_task(task_id::UInt64)::Int32
 * 关闭给定数据读取任务。成功返回0，失败返回错误码。
"""
function hdb_close_read_task(task_id::UInt64)::Int32
    ccall((:hdb_close_read_task, lib), Cint, (UInt64,), task_id)
end
export hdb_close_read_task

"""
    HDBFrame
 * hdb_read_frame / hdb_client_read_frame 的返回结果（已拷贝为Julia数组）。
 *
 * - symbol_idxes      每行对应代码在文件全量代码表中的索引
 * - trading_days      每行交易日
 * - local_times       每行Unix时间(毫秒)
 * - time_point_seqs   每行的时间序号
 * - field_types       每个字段的HFieldType
 * - data              每个字段一列数据，元素类型由field_types决定
"""
struct HDBFrame
    rows_num::Int
    symbol_idxes::Vector{Int32}
    trading_days::Vector{Int32}
    local_times::Vector{Int64}
    time_point_seqs::Vector{Int32}
    field_types::Vector{Int32}
    data::Vector{Vector}
end
export HDBFrame

# 按字段类型拷贝一列数据（数组类型的字段在frame中按单个元素展开）
function _copy_column(p::Ptr{UInt8}, field_type::Integer, rows::Integer)
    T = type_tuple[field_type+1]
    p == C_NULL && return T[]
    return copy(unsafe_wrap(Array, Ptr{T}(p), rows))
end

# 将 pack(1) 布局的 HDataFrame 字节缓冲转换为 HDBFrame
# FinancialStruct 用 CBinding 按 clang 布局生成 HDataFrame，指针字段偏移与 pack(1) 一致，
# 可直接 unsafe_load。
function _load_frame(buf::Vector{UInt8})::HDBFrame
    frame = GC.@preserve buf unsafe_load(Ptr{HDataFrame}(pointer(buf)))
    rows = Int(frame.rows_num)
    nfields = Int(frame.fields_num)
    _wrap(p::Ptr, T) = p == C_NULL ? T[] : copy(unsafe_wrap(Array, Ptr{T}(p), rows))
    symbol_idxes = _wrap(Ptr{Int32}(frame.symbol_idxes), Int32)
    trading_days = _wrap(Ptr{Int32}(frame.trading_days), Int32)
    local_times = _wrap(Ptr{Int64}(frame.local_times), Int64)
    time_point_seqs = _wrap(Ptr{Int32}(frame.time_point_seqs), Int32)
    field_types_ptr = Ptr{Int32}(frame.field_types)
    field_types = field_types_ptr == C_NULL ? Int32[] : copy(unsafe_wrap(Array, field_types_ptr, nfields))
    data = Vector{Vector}(undef, nfields)
    data_ptr = Ptr{Ptr{UInt8}}(frame.data)
    for i = 1:nfields
        col = data_ptr == C_NULL ? Ptr{UInt8}(C_NULL) : unsafe_load(data_ptr, i)
        data[i] = _copy_column(col, field_types[i], rows)
    end
    return HDBFrame(rows, symbol_idxes, trading_days, local_times, time_point_seqs, field_types, data)
end

"""
    hdb_read_frame(file_id::UInt64, symbol_list, type::String, field_list;
        begin_date=0, begin_time=0, end_date=0, end_time=0, thread_num=4)::Union{HDBFrame,Nothing}
 * 从文件中读取包含指定字段的数据表格。系统保证返回的每行数据严格时序递增。
 *
 * @param symbol_list   代码列表(逗号分隔字符串或 Vector/Tuple{String})
 * @param type          数据类型名(仅支持一个)
 * @param field_list    字段列表(逗号分隔字符串或 Vector/Tuple{String})。
 *                      数组字段需指定元素索引，如 bid_price.0,ask_price.0
 *
 * @return              成功返回HDBFrame，失败返回nothing（错误码见 hdb_last_error()）
"""
function hdb_read_frame(file_id::UInt64, symbol_list, type::String, field_list;
        begin_date::Integer = 0, begin_time::Integer = 0, end_date::Integer = 0, end_time::Integer = 0,
        thread_num::Integer = 4)::Union{HDBFrame,Nothing}
    buf = zeros(UInt8, sizeof(HDataFrame))
    errcode = GC.@preserve buf ccall((:hdb_read_frame, lib), Cint,
        (UInt64, Cint, Cint, Cint, Cint, Cstring, Cstring, Cstring, Ptr{UInt8}, Cint),
        file_id, begin_date, begin_time, end_date, end_time,
        _joinlist(symbol_list), type, _joinlist(field_list), pointer(buf), thread_num)
    errcode == 0 || return nothing
    return _load_frame(buf)
end
export hdb_read_frame

"""
    hdb_calc_data_items_count(file_id::UInt64, symbol_list, type_list;
        begin_date=0, begin_time=0, end_date=0, end_time=0)::Int64
 * 计算并返回满足指定读取条件的数据记录的数量。
 *
 * @return              成功返回记录数量，失败返回负的错误码。
"""
function hdb_calc_data_items_count(file_id::UInt64, symbol_list, type_list;
        begin_date::Integer = 0, begin_time::Integer = 0, end_date::Integer = 0, end_time::Integer = 0)::Int64
    ccall((:hdb_calc_data_items_count, lib), Int64, (UInt64, Cint, Cint, Cint, Cint, Cstring, Cstring),
        file_id, begin_date, begin_time, end_date, end_time, _joinlist(symbol_list), _joinlist(type_list))
end
export hdb_calc_data_items_count

"""
    hdb_set_attribute(file_id::UInt64, key::String, type::HDataType, data::Vector{UInt8})::Cint
 * 向给定HDB文件设置一个指定名称、指定数据类型的属性数据。成功返回0，失败返回错误码。
"""
function hdb_set_attribute(file_id::UInt64, key::String, type::HDataType, data::AbstractVector{UInt8})::Cint
    type_r = Ref{HDataType}(type)
    bytes = data isa Vector{UInt8} ? data : Vector{UInt8}(data)
    ccall((:hdb_set_attribute, lib), Cint, (UInt64, Cstring, Ptr{HDataType}, Ptr{UInt8}), file_id, key, type_r, bytes)
end
export hdb_set_attribute

"""
    hdb_get_attribute(file_id::UInt64, key::String, size::Integer=4096)::Union{Tuple{HDataType,Vector{UInt8}},Nothing}
 * 从HDB文件获取指定名称的属性数据，缓冲不足时自动扩容重试。
 *
 * @return              成功返回 (属性数据类型定义, 属性数据字节)，失败返回nothing
"""
function hdb_get_attribute(file_id::UInt64, key::String, size::Integer = 4096)
    type_r = Ref{HDataType}()
    data = Vector{UInt8}(undef, size)
    size_r = Ref{Cint}(size)
    errcode = ccall((:hdb_get_attribute, lib), Cint, (UInt64, Cstring, Ptr{HDataType}, Ptr{UInt8}, Ptr{Cint}),
        file_id, key, type_r, data, size_r)
    if errcode == Int(FinancialStruct.HRetCode_NotEnoughMemory) && size_r[] > size
        return hdb_get_attribute(file_id, key, size_r[])
    end
    errcode == 0 || return nothing
    return type_r[], data[1:size_r[]]
end
export hdb_get_attribute

"""
    hdb_remove_attribute(file_id::UInt64, key::String)::Cint
 * 从给定HDB文件删除指定名称的属性数据。成功返回0，失败返回错误码。
"""
function hdb_remove_attribute(file_id::UInt64, key::String)::Cint
    ccall((:hdb_remove_attribute, lib), Cint, (UInt64, Cstring), file_id, key)
end
export hdb_remove_attribute

"""
    hdb_update_datatypes(file_id::UInt64, data_types::Vector{HDataType})::Cint
 * 更新文件数据类型定义：支持增加新的数据类型，或更改现有类型的类型名/字段名。
 * 改变现有数据类型的字段数量或字段类型将返回错误。成功返回0，失败返回错误码。
"""
function hdb_update_datatypes(file_id::UInt64, data_types::Vector{HDataType})::Cint
    ccall((:hdb_update_datatypes, lib), Cint, (UInt64, Ptr{HDataType}, Cint), file_id, data_types, length(data_types))
end
export hdb_update_datatypes

"""
    hdb_test_file_exist(db_id::UInt64, path::String)::Cint
 * 测试给定路径的HDB文件是否存在。存在返回0，否则返回错误码（不是布尔值）。
"""
function hdb_test_file_exist(db_id::UInt64, path::String)::Cint
    ccall((:hdb_test_file_exist, lib), Cint, (UInt64, Cstring), db_id, path)
end
export hdb_test_file_exist

"""
    hdb_remove_file(db_id::UInt64, path::String)::Cint
 * 删除给定路径的HDB文件。成功返回0，失败返回错误码。
"""
function hdb_remove_file(db_id::UInt64, path::String)::Cint
    ccall((:hdb_remove_file, lib), Cint, (UInt64, Cstring), db_id, path)
end
export hdb_remove_file

"""
    hdb_last_error()::Int32
 * 获取当前线程最近一次API调用的错误码。
"""
function hdb_last_error()::Int32
    ccall((:hdb_last_error, lib), Cint, ())
end
export hdb_last_error

function _read_holidays(holidayfile::String)::Vector{Date}
    isfile(holidayfile) || return Date[]
    info = strip(read(holidayfile, String))
    isempty(info) && return Date[]
    return [Date(strip(s)) for s in split(info, ',') if !isempty(strip(s))]
end

function trade_date(holidayfile::String, begin_date::Date, end_date::Date)::Vector{Date}
    lholiday = _read_holidays(holidayfile)
    dates = Date[]
    while begin_date <= end_date
        if dayofweek(begin_date) <= 5 && !(begin_date in lholiday)
            push!(dates, begin_date)
        end
        begin_date += Day(1)
    end
    return dates
end
export trade_date

function next_trade_date(holidayfile::String, begin_date::Date)::Date
    lholiday = _read_holidays(holidayfile)
    next_date = begin_date + Day(1)
    for i in 1:50
        if dayofweek(next_date) <= 5 && !(next_date in lholiday)
            return next_date
        end
        next_date += Day(1)
    end
    return next_date
end
export next_trade_date

# ===========================================================================
# 客户端接口 (hdbclient)
# ===========================================================================

"""
    hdb_open_client(host::String, port::String, username::String,
                    password::String, op_timeout::Integer = 60000)::UInt64
 * 打开HDB客户端，建立和服务端之间的连接，执行用户登陆等初始化操作。
 *
 * 注意：如果连接/登陆失败或连接建立后出现网络错误导致连接断开，任何后续
 * 操作都将返回网络错误。用户需要关闭当前客户端，打开新的HDB客户端。
 *
 * @param op_timeout     任一操作超时时间(单位毫秒)，默认60000。若操作超时，接口库将主动关闭当前连接
 *
 * @return               成功返回客户端句柄，失败返回0
"""
function hdb_open_client(host::String, port::Union{String,Integer}, username::String,
                         password::String, op_timeout::Integer = 60000)::UInt64
    ccall((:hdb_open_client, clientlib), UInt64, (Cstring, Cstring, Cstring, Cstring, Cint),
        host, string(port), username, password, op_timeout)
end
export hdb_open_client

"""
    hdb_close_client(cid::UInt64)::Cint
 * 关闭HDB客户端。成功返回0，失败返回错误码。
"""
function hdb_close_client(cid::UInt64)::Cint
    ccall((:hdb_close_client, clientlib), Cint, (UInt64,), cid)
end
export hdb_close_client

"""
    hdb_client_open_file(cid::UInt64, path::String, len::Integer = 20)::Tuple{UInt64,Cint,Base.RefValue{HDataType},Vector{HDataType}}
 * 请求服务端打开给定路径的HDB文件。
 *
 * @param path          文件路径（不带扩展名）。内存缓存文件需加前缀 memory/，Ring文件为 memory/ring/
 * @param len           数据类型定义数组容量，不足时自动重试
 *
 * @return              (file_id, type_num, ci_type_r, data_types)；失败 file_id == 0
"""
function hdb_client_open_file(cid::UInt64, path::String, len::Integer = 20)::Tuple{UInt64,Cint,Base.RefValue{HDataType},Vector{HDataType}}
    ci_type_r = Ref{HDataType}()
    data_types = Vector{HDataType}(undef, len)
    type_num_r = Ref{Cint}(len)
    fileid = ccall((:hdb_client_open_file, clientlib), UInt64,
        (UInt64, Cstring, Ptr{HDataType}, Ptr{HDataType}, Ptr{Cint}),
        cid, path, ci_type_r, data_types, type_num_r)
    if fileid == 0 && hdb_client_last_error() == Int32(FinancialStruct.HRetCode_NotEnoughMemory)
        return hdb_client_open_file(cid, path, max(len, 1) * 2)
    end
    return fileid, type_num_r[], ci_type_r, data_types
end
export hdb_client_open_file

"""
    hdb_client_close_file(file_id::UInt64)::Cint
 * 请求服务端关闭HDB文件。成功返回0，失败返回错误码。
"""
function hdb_client_close_file(file_id::UInt64)::Cint
    ccall((:hdb_client_close_file, clientlib), Cint, (UInt64,), file_id)
end
export hdb_client_close_file

"""
    hdb_client_test_file_exist(cid::UInt64, path::String)::Cint
 * 测试服务端给定路径的HDB文件是否存在。存在返回0，否则返回错误码。
"""
function hdb_client_test_file_exist(cid::UInt64, path::String)::Cint
    ccall((:hdb_client_test_file_exist, clientlib), Cint, (UInt64, Cstring), cid, path)
end
export hdb_client_test_file_exist

"""
    hdb_client_read_codetable(file_id::UInt64, cl_name::String = "", no_data::Bool = false)::Vector{HCodeInfo}
 * 从服务端读取代码表。
 *
 * @param cl_name       代码列表名称。为空字符串时读取全市场所有代码信息。
 * @param no_data       是否跳过data字段（为true时HCodeInfo.data无效）
 *
 * @return              代码信息数组，失败返回空数组
"""
function hdb_client_read_codetable(file_id::UInt64, cl_name::String = "", no_data::Bool = false)::Vector{HCodeInfo}
    count_r = Ref{Cint}(0)
    errcode = ccall((:hdb_client_read_codetable, clientlib), Cint, (UInt64, Cstring, Bool, Ptr{HCodeInfo}, Ptr{Cint}),
        file_id, cl_name, no_data, C_NULL, count_r)
    if 0 == errcode
        codes = Vector{HCodeInfo}(undef, Int(count_r[]))
        errcode = ccall((:hdb_client_read_codetable, clientlib), Cint, (UInt64, Cstring, Bool, Ptr{HCodeInfo}, Ptr{Cint}),
            file_id, cl_name, no_data, codes, count_r)
        if 0 == errcode
            return codes[1:count_r[]]
        end
    end
    return HCodeInfo[]
end
export hdb_client_read_codetable

"""
    hdb_client_read_codeinfo(file_id::UInt64, symbol::String)::Union{HCodeInfo,Nothing}
 * 从服务端读取指定代码的代码信息，失败返回nothing。
"""
function hdb_client_read_codeinfo(file_id::UInt64, symbol::String)
    codeinfo = Ref{HCodeInfo}()
    errcode = ccall((:hdb_client_read_codeinfo, clientlib), Cint, (UInt64, Cstring, Ptr{HCodeInfo}), file_id, symbol, codeinfo)
    return errcode == 0 ? codeinfo[] : nothing
end
export hdb_client_read_codeinfo

"""
    hdb_client_read_all_codelists(file_id::UInt64)::Vector{String}
 * 从服务端读取指定HDB文件之前写入的所有代码列表，失败返回空数组。
"""
function hdb_client_read_all_codelists(file_id::UInt64)::Vector{String}
    count_r = Ref{Cint}(0)
    errcode = ccall((:hdb_client_read_all_codelists, clientlib), Cint, (UInt64, Ptr{Ptr{UInt8}}, Ptr{Cint}), file_id, C_NULL, count_r)
    if 0 == errcode
        cl_name = Vector{Ptr{UInt8}}(undef, Int(count_r[]))
        errcode = ccall((:hdb_client_read_all_codelists, clientlib), Cint, (UInt64, Ptr{Ptr{UInt8}}, Ptr{Cint}), file_id, cl_name, count_r)
        if 0 == errcode
            return _unsafe_str.(cl_name[1:count_r[]])
        end
    end
    return String[]
end
export hdb_client_read_all_codelists

"""
    hdb_client_open_read_task(file_id::UInt64, symbol_list, type_list;
        begin_date=0, begin_time=0, end_date=0, end_time=0,
        offset=0, read_mode=HClientRT_Normal)::UInt64
 * 请求服务端开启数据读取任务。
 *
 * @param symbol_list   代码列表(逗号分隔字符串或 Vector/Tuple{String})
 * @param type_list     数据类型名列表(逗号分隔字符串或 Vector/Tuple{String})
 * @param offset        开始读取位置偏移，HClientRT_Latest模式下无意义
 * @param read_mode     HClientRT_Normal(默认) / HClientRT_Latest(读内存文件中每个标的每个类型的最新一条)
 *
 * @return              成功返回客户端数据读取任务句柄，失败返回0
"""
function hdb_client_open_read_task(file_id::UInt64, symbol_list, type_list;
        begin_date::Integer = 0, begin_time::Integer = 0, end_date::Integer = 0, end_time::Integer = 0,
        offset::Integer = 0, read_mode::Union{HClientReadTaskOption,Integer} = FinancialStruct.HClientRT_Normal)::UInt64
    ccall((:hdb_client_open_read_task, clientlib), UInt64,
        (UInt64, Cint, Cint, Cint, Cint, Cstring, Cstring, Int64, Cint),
        file_id, begin_date, begin_time, end_date, end_time,
        _joinlist(symbol_list), _joinlist(type_list), offset, Integer(read_mode))
end
export hdb_client_open_read_task

"""
    hdb_client_read_items(task_id::UInt64, len::Integer)::Vector{HDataItem}
 * 从服务端已打开的数据读取任务依次读取最多len条数据记录。系统保证返回的数据记录严格时序递增。
 * 无数据或失败返回空数组（错误码见 hdb_client_last_error()）。
"""
function hdb_client_read_items(task_id::UInt64, len::Integer)::Vector{HDataItem}
    count_r = Ref{Cint}(len)
    items = Vector{HDataItem}(undef, len)
    errcode = ccall((:hdb_client_read_items, clientlib), Cint, (UInt64, Ptr{HDataItem}, Ptr{Cint}), task_id, items, count_r)
    if errcode == 0 && count_r[] > 0
        return items[1:count_r[]]
    end
    return HDataItem[]
end
export hdb_client_read_items

"""
    hdb_client_read_items_ex(task_id::UInt64, len::Integer,
        flags=HClientReadItems_Default)::Tuple{Cint,Vector{HDataItem}}
 * 从服务端已打开的数据读取任务读取最多len条数据记录（带读取选项）。
 *
 * @param flags         HClientReadItems_Default / HClientReadItems_NoWait（无新数据立即返回HRetCode_Continue）
 *
 * @return              (错误码, 数据记录数组)；错误码为0表示成功
"""
function hdb_client_read_items_ex(task_id::UInt64, len::Integer,
        flags::Union{HClientReadItemsFlag,Integer} = FinancialStruct.HClientReadItems_Default)::Tuple{Cint,Vector{HDataItem}}
    count_r = Ref{Cint}(len)
    items = Vector{HDataItem}(undef, len)
    errcode = ccall((:hdb_client_read_items_ex, clientlib), Cint, (UInt64, Ptr{HDataItem}, Ptr{Cint}, Cint),
        task_id, items, count_r, Integer(flags))
    if errcode == 0 && count_r[] > 0
        return errcode, items[1:count_r[]]
    end
    return errcode, HDataItem[]
end
export hdb_client_read_items_ex

"""
    hdb_client_close_read_task(task_id::UInt64)::Int32
 * 请求服务端关闭给定数据读取任务。成功返回0，失败返回错误码。
"""
function hdb_client_close_read_task(task_id::UInt64)::Int32
    ccall((:hdb_client_close_read_task, clientlib), Cint, (UInt64,), task_id)
end
export hdb_client_close_read_task

"""
    hdb_client_open_ring_read_task(file_id::UInt64, symbol_list, type_list;
        start_mode=HRingRead_FromOldest, start_seq=0, loss_policy=HRingLoss_Skip)::UInt64
 * 打开Ring内存文件(memory/ring/...)读取任务。
 *
 * @param symbol_list   代码列表，空表示所有代码
 * @param type_list     数据类型列表，空表示所有类型
 * @param start_mode    HRingRead_FromOldest / HRingRead_FromNext / HRingRead_FromSeq
 * @param start_seq     start_mode为HRingRead_FromSeq时生效
 * @param loss_policy   HRingLoss_Skip / HRingLoss_Error
 *
 * @return              成功返回客户端读取任务句柄，失败返回0
"""
function hdb_client_open_ring_read_task(file_id::UInt64, symbol_list, type_list;
        start_mode::Union{HRingReadStartMode,Integer} = FinancialStruct.HRingRead_FromOldest,
        start_seq::Integer = 0,
        loss_policy::Union{HRingReadLossPolicy,Integer} = FinancialStruct.HRingLoss_Skip)::UInt64
    ccall((:hdb_client_open_ring_read_task, clientlib), UInt64, (UInt64, Cstring, Cstring, Cint, Int64, Cint),
        file_id, _joinlist(symbol_list), _joinlist(type_list), Integer(start_mode), start_seq, Integer(loss_policy))
end
export hdb_client_open_ring_read_task

"""
    hdb_client_read_ring_items(task_id::UInt64, len::Integer)::Tuple{Cint,Vector{HDataItem},Int64,Int64}
 * 读取Ring内存文件记录。
 *
 * @return              (错误码, 数据记录数组, next_seq 下次应继续读取的seq, dropped_count 累计跳过记录数)
"""
function hdb_client_read_ring_items(task_id::UInt64, len::Integer)::Tuple{Cint,Vector{HDataItem},Int64,Int64}
    count_r = Ref{Cint}(len)
    items = Vector{HDataItem}(undef, len)
    next_seq = Ref{Int64}(0)
    dropped = Ref{Int64}(0)
    errcode = ccall((:hdb_client_read_ring_items, clientlib), Cint,
        (UInt64, Ptr{HDataItem}, Ptr{Cint}, Ptr{Int64}, Ptr{Int64}),
        task_id, items, count_r, next_seq, dropped)
    res = (errcode == 0 && count_r[] > 0) ? items[1:count_r[]] : HDataItem[]
    return errcode, res, next_seq[], dropped[]
end
export hdb_client_read_ring_items

"""
    hdb_client_close_ring_read_task(task_id::UInt64)::Cint
 * 关闭Ring内存文件读取任务。成功返回0，失败返回错误码。
"""
function hdb_client_close_ring_read_task(task_id::UInt64)::Cint
    ccall((:hdb_client_close_ring_read_task, clientlib), Cint, (UInt64,), task_id)
end
export hdb_client_close_ring_read_task

"""
    hdb_client_read_frame(file_id::UInt64, symbol_list, type::String, field_list;
        begin_date=0, begin_time=0, end_date=0, end_time=0)::Union{HDBFrame,Nothing}
 * 从服务端已打开的文件读取包含指定字段的数据表格。
 *
 * @param type          数据类型名，只支持一个类型
 * @param field_list    字段列表；数组字段需指定元素索引，如 bid_price.0
 *
 * @return              成功返回HDBFrame，失败返回nothing（错误码见 hdb_client_last_error()）
"""
function hdb_client_read_frame(file_id::UInt64, symbol_list, type::String, field_list;
        begin_date::Integer = 0, begin_time::Integer = 0, end_date::Integer = 0, end_time::Integer = 0)::Union{HDBFrame,Nothing}
    buf = zeros(UInt8, sizeof(HDataFrame))
    errcode = GC.@preserve buf ccall((:hdb_client_read_frame, clientlib), Cint,
        (UInt64, Cint, Cint, Cint, Cint, Cstring, Cstring, Cstring, Ptr{UInt8}),
        file_id, begin_date, begin_time, end_date, end_time,
        _joinlist(symbol_list), type, _joinlist(field_list), pointer(buf))
    errcode == 0 || return nothing
    return _load_frame(buf)
end
export hdb_client_read_frame

"""
    hdb_client_calc_data_items_count(file_id::UInt64, symbol_list, type_list;
        begin_date=0, begin_time=0, end_date=0, end_time=0)::Int64
 * 计算并返回满足指定读取条件的数据记录的数量。成功返回数量，失败返回负的错误码。
"""
function hdb_client_calc_data_items_count(file_id::UInt64, symbol_list, type_list;
        begin_date::Integer = 0, begin_time::Integer = 0, end_date::Integer = 0, end_time::Integer = 0)::Int64
    ccall((:hdb_client_calc_data_items_count, clientlib), Int64, (UInt64, Cint, Cint, Cint, Cint, Cstring, Cstring),
        file_id, begin_date, begin_time, end_date, end_time, _joinlist(symbol_list), _joinlist(type_list))
end
export hdb_client_calc_data_items_count

"""
    hdb_client_read_file(cid::UInt64, path::String, offset::Integer, len::Integer, use_compress::Bool=true)::Vector{UInt8}
 * 从服务端读取指定文件从给定偏移开始的一段数据内容。
 * 单次读取长度不能超过HDB_MAX_CLIENT_FILE_READ_SIZE(250KB)。失败返回空数组。
"""
function hdb_client_read_file(cid::UInt64, path::String, offset::Integer, len::Integer, use_compress::Bool = true)::Vector{UInt8}
    len > HDB_MAX_CLIENT_FILE_READ_SIZE && throw(ArgumentError("len exceeds HDB_MAX_CLIENT_FILE_READ_SIZE"))
    cdata = Vector{UInt8}(undef, len)
    len_r = Ref{Cint}(len)
    errcode = ccall((:hdb_client_read_file, clientlib), Cint, (UInt64, Cstring, Int64, Ptr{UInt8}, Ptr{Cint}, Bool),
        cid, path, offset, cdata, len_r, use_compress)
    if 0 == errcode && len_r[] > 0
        return cdata[1:len_r[]]
    end
    return UInt8[]
end
export hdb_client_read_file

"""
    hdb_client_get_folder_files(cid::UInt64, folder::String)::Vector{String}
 * 获取服务端指定子文件夹下的文件列表，失败返回空数组。
"""
function hdb_client_get_folder_files(cid::UInt64, folder::String)::Vector{String}
    list_r = Ref{Ptr{UInt8}}(C_NULL)
    errcode = ccall((:hdb_client_get_folder_files, clientlib), Cint, (UInt64, Cstring, Ptr{Ptr{UInt8}}), cid, folder, list_r)
    errcode == 0 || return String[]
    s = _unsafe_str(list_r[])
    return isempty(s) ? String[] : String.(split(s, ','))
end
export hdb_client_get_folder_files

"""
    hdb_client_get_mem_files(cid::UInt64)::Vector{String}
 * 获取服务端内存文件的文件列表，失败返回空数组。
"""
function hdb_client_get_mem_files(cid::UInt64)::Vector{String}
    list_r = Ref{Ptr{UInt8}}(C_NULL)
    errcode = ccall((:hdb_client_get_mem_files, clientlib), Cint, (UInt64, Ptr{Ptr{UInt8}}), cid, list_r)
    errcode == 0 || return String[]
    s = _unsafe_str(list_r[])
    return isempty(s) ? String[] : String.(split(s, ','))
end
export hdb_client_get_mem_files

"""
    hdb_client_set_thread_affinity(cid::UInt64, cpu_list::Vector{<:Integer})::Cint
 * 设置客户端I/O线程的CPU绑定列表。cpu_list为空时清除绑定。成功返回0，失败返回错误码。
"""
function hdb_client_set_thread_affinity(cid::UInt64, cpu_list::AbstractVector{<:Integer})::Cint
    cpus = Cint.(cpu_list)
    ccall((:hdb_client_set_thread_affinity, clientlib), Cint, (UInt64, Ptr{Cint}, Cint),
        cid, isempty(cpus) ? C_NULL : cpus, length(cpus))
end
export hdb_client_set_thread_affinity

"""
    hdb_client_last_error()::Int32
 * 获取当前线程最近一次客户端API调用的错误码。
"""
function hdb_client_last_error()::Int32
    ccall((:hdb_client_last_error, clientlib), Cint, ())
end
export hdb_client_last_error

# ===========================================================================
# 客户端管理接口 (hdb_manage.h，需以管理员登陆)
# ===========================================================================

"""
    hdb_client_create_file(cid::UInt64, path::String, ci_type::Union{HDataType,Nothing},
        data_types::Vector{HDataType}; packet_size=128*1024, option=HClientCF_FailOnExist,
        scheduled_close_time_ms=0)::UInt64
 * 请求服务端创建给定路径的HDB内存文件（路径以 memory/ 为前缀）。
 *
 * @param option                    HClientCF_FailOnExist / HClientCF_ClearCurrData / HClientCF_AppendData
 * @param scheduled_close_time_ms   为0时由客户端显式关闭；>0时由服务端在指定Unix毫秒时间统一关闭并刷盘
 *
 * @return              成功返回客户端内存文件句柄，失败返回0
"""
function hdb_client_create_file(cid::UInt64, path::String, ci_type::Union{HDataType,Nothing},
        data_types::Vector{HDataType}; packet_size::Integer = 128 * 1024,
        option::Union{HClientCreateFileOption,Integer} = FinancialStruct.HClientCF_FailOnExist,
        scheduled_close_time_ms::Integer = 0)::UInt64
    ci_ref = ci_type === nothing ? nothing : Ref{HDataType}(ci_type)
    GC.@preserve ci_ref ccall((:hdb_client_create_file, clientlib), UInt64,
        (UInt64, Cstring, Ptr{HDataType}, Ptr{HDataType}, Cint, Cint, Cint, Int64),
        cid, path, ci_ref === nothing ? C_NULL : Base.unsafe_convert(Ptr{HDataType}, ci_ref),
        data_types, length(data_types), packet_size, Integer(option), scheduled_close_time_ms)
end
export hdb_client_create_file

"""
    hdb_client_create_ring_file(cid::UInt64, path::String, ci_type::Union{HDataType,Nothing},
        data_types::Vector{HDataType}, slot_count::Integer;
        flush_mode=HRingFlush_None, flush_batch_mb=0)::UInt64
 * 请求服务端创建Ring内存文件（路径必须以 memory/ring/ 为前缀）。
 *
 * @param flush_mode        HRingFlush_None / HRingFlush_BeforeOverwrite
 * @param flush_batch_mb    覆盖前同步刷盘批大小，0表示使用服务端默认值
 *
 * @return              成功返回客户端文件句柄，失败返回0
"""
function hdb_client_create_ring_file(cid::UInt64, path::String, ci_type::Union{HDataType,Nothing},
        data_types::Vector{HDataType}, slot_count::Integer;
        flush_mode::Union{HRingFlushMode,Integer} = FinancialStruct.HRingFlush_None,
        flush_batch_mb::Integer = 0)::UInt64
    ci_ref = ci_type === nothing ? nothing : Ref{HDataType}(ci_type)
    GC.@preserve ci_ref ccall((:hdb_client_create_ring_file, clientlib), UInt64,
        (UInt64, Cstring, Ptr{HDataType}, Ptr{HDataType}, Cint, Cint, Cint, Cint),
        cid, path, ci_ref === nothing ? C_NULL : Base.unsafe_convert(Ptr{HDataType}, ci_ref),
        data_types, length(data_types), slot_count, Integer(flush_mode), flush_batch_mb)
end
export hdb_client_create_ring_file

"""
    hdb_client_write_codes(fid::UInt64, codes::Vector{HCodeInfo})::Cint
 * 向服务端内存文件写入代码信息（仅支持memory文件）。成功返回0，失败返回错误码。
"""
function hdb_client_write_codes(fid::UInt64, codes::Vector{HCodeInfo})::Cint
    ccall((:hdb_client_write_codes, clientlib), Cint, (UInt64, Ptr{HCodeInfo}, Cint), fid, codes, length(codes))
end
export hdb_client_write_codes

"""
    hdb_client_write_codelist(fid::UInt64, cl_name::String, symbol_list)::Cint
 * 向服务端内存文件写入一个代码列表（仅支持memory文件）。成功返回0，失败返回错误码。
"""
function hdb_client_write_codelist(fid::UInt64, cl_name::String, symbol_list)::Cint
    ccall((:hdb_client_write_codelist, clientlib), Cint, (UInt64, Cstring, Cstring), fid, cl_name, _joinlist(symbol_list))
end
export hdb_client_write_codelist

"""
    hdb_client_write_items(fid::UInt64, items::Vector{HDataItem})::Cint
 * 向服务端内存文件写入数据记录。成功返回0，失败返回错误码。
"""
function hdb_client_write_items(fid::UInt64, items::Vector{HDataItem})::Cint
    ccall((:hdb_client_write_items, clientlib), Cint, (UInt64, Ptr{HDataItem}, Cint), fid, items, length(items))
end
export hdb_client_write_items

"""
    hdb_client_write_file(cid::UInt64, path::String, offset::Integer, data::Vector{UInt8}, use_compress::Bool=true)::Cint
 * 向服务端写入指定文件从给定偏移开始的一段数据内容。
 * 单次写入长度不能超过HDB_MAX_CLIENT_FILE_WRITE_SIZE(250KB)。成功返回0，失败返回错误码。
"""
function hdb_client_write_file(cid::UInt64, path::String, offset::Integer, data::Vector{UInt8}, use_compress::Bool = true)::Cint
    length(data) > HDB_MAX_CLIENT_FILE_WRITE_SIZE && throw(ArgumentError("data exceeds HDB_MAX_CLIENT_FILE_WRITE_SIZE"))
    ccall((:hdb_client_write_file, clientlib), Cint, (UInt64, Cstring, Int64, Ptr{UInt8}, Cint, Bool),
        cid, path, offset, data, length(data), use_compress)
end
export hdb_client_write_file

"""
    hdb_client_exec_command(cid::UInt64, cmd_id::String, req_params::Vector{String}=String[])::Tuple{Cint,String}
 * 向服务端请求执行一条管理命令：updateUser / removeUser / getUsers / getSessions / removeFile。
 *
 * @return              (错误码, 命令响应字符串)
"""
function hdb_client_exec_command(cid::UInt64, cmd_id::String, req_params::Vector{String} = String[])::Tuple{Cint,String}
    reply_r = Ref{Ptr{UInt8}}(C_NULL)
    params = [Base.unsafe_convert(Cstring, Base.cconvert(Cstring, p)) for p in req_params]
    errcode = GC.@preserve req_params params ccall((:hdb_client_exec_command, clientlib), Cint,
        (UInt64, Cstring, Ptr{Cstring}, Cint, Ptr{Ptr{UInt8}}),
        cid, cmd_id, isempty(params) ? C_NULL : params, length(params), reply_r)
    return errcode, _unsafe_str(reply_r[])
end
export hdb_client_exec_command

end
