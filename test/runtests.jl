using HDB
using CBinding
using FinancialStruct
using Test
using Dates

const FS = FinancialStruct

# 新版 FinancialStruct 用 CBinding 生成结构体：char[N] 为 Carray，字段为只读（无 setindex!），
# 用 HDB 提供的 str_to_carray_memcpy 构造 -- 见 Q-0026 说明。
car(s, n) = str_to_carray_memcpy(s, Val(n))

make_field(name, ftype, size) = FS.HDataField(
    field_name = car(name, FS.HDB_MAX_FIELDNAME_SIZE),
    field_type = Cint(ftype), field_op = Cint(FS.HFieldEncodeOp_Raw),
    field_size = Cint(size), field_flags = Cint(0))

const EMPTY_FIELD = FS.HDataField(
    field_name = car("", FS.HDB_MAX_FIELDNAME_SIZE),
    field_type = Cint(0), field_op = Cint(0), field_size = Cint(0), field_flags = Cint(0))

# HDataType.fields 是 Carray{父类型,512}，用字节缓冲 + 偏移写入构造更稳妥
function make_type(name, fields::Vector{FS.HDataField})
    buf = zeros(UInt8, sizeof(FS.HDataType))
    GC.@preserve buf begin
        p = pointer(buf)
        nb = Vector{UInt8}(name)
        unsafe_copyto!(Ptr{UInt8}(p), pointer(nb), min(length(nb), FS.HDB_MAX_TYPENAME_SIZE))
        unsafe_store!(Ptr{Cint}(p + 32), Cint(length(fields)))
        fd_size = sizeof(FS.HDataField)
        for (i, f) in enumerate(fields)
            unsafe_store!(Ptr{FS.HDataField}(p + 36 + (i - 1) * fd_size), f)
        end
        unsafe_store!(Ptr{Cint}(p + 36 + FS.HDB_MAX_DATA_FIELD_NUM * fd_size),
            Cint(sum(f.field_size for f in fields)))
    end
    return GC.@preserve buf unsafe_load(Ptr{FS.HDataType}(pointer(buf)))
end

# 与 TestData 类型对应的记录结构（pack(1)：Float32 + Int64 + Int64 = 20字节）
const TESTDATA_SIZE = 20
function pack_testdata(price::Float32, volume::Int64, ts::Int64)
    buf = zeros(UInt8, TESTDATA_SIZE)
    GC.@preserve buf begin
        p = pointer(buf)
        unsafe_store!(Ptr{Float32}(p), price)
        unsafe_store!(Ptr{Int64}(p + 4), volume)
        unsafe_store!(Ptr{Int64}(p + 12), ts)
    end
    return buf
end

const TEST_DB = joinpath(@__DIR__, "..", "test_db")
const TEST_FILE = "test_sdk3_file"

@testset "HDB.jl (HDB_SDK $(HDB.HDB_SDK_VERSION))" begin
    @testset "结构体布局 (pack(1))" begin
        @test sizeof(HDB.HDataField) == 48
        @test sizeof(HDB.HDataType) == 24616
        @test sizeof(HDB.HCodeInfo) == 296
        @test sizeof(HDB.HDataItem) == 56
        # CBinding 结构体不支持 Base.fieldtype(T, ::Symbol)，按字段名查
        ft(T, name) = fieldtypes(T)[findfirst(==(name), fieldnames(T))]
        @test ft(HDB.HDataItem, :type_id) == Int16
        @test ft(HDB.HDataItem, :microsecond) == Int16
        @test ft(HDB.HDataItem, :data) == CBinding.Cptr{CBinding.Cconst{UInt8}}
        @test fieldnames(HDB.HDataItem) == (:symbol, :index, :trading_day, :local_time,
            :time_point_seq_no, :type_id, :microsecond, :data)
        # 用字节偏移核对 layout（CBinding 已按 clang 的 pack(1) 布局）
        buf = zeros(UInt8, sizeof(HDB.HDataItem))
        GC.@preserve buf begin
            p = pointer(buf)
            unsafe_store!(Ptr{Cint}(p + 24), Cint(7))
            unsafe_store!(Ptr{Int64}(p + 32), Int64(123))
            unsafe_store!(Ptr{Int16}(p + 44), Int16(3))
            unsafe_store!(Ptr{Int16}(p + 46), Int16(4))
            it = unsafe_load(Ptr{HDB.HDataItem}(p))
            @test it.index == 7 && it.local_time == 123
            @test it.type_id == 3 && it.microsecond == 4
        end
        @test length(HDB.type_tuple) == 26
        @test FS.HDB_SDK_VERSION == HDB.HDB_SDK_VERSION
    end

    @testset "generate_cstruct: 新版字段类型" begin
        t = [make_type("SdkNewTypes", [make_field("s", FS.HFieldType_ShortArray, 4),
                                       make_field("us", FS.HFieldType_UShortArray, 4),
                                       make_field("d", FS.HFieldType_DoubleArray, 16),
                                       make_field("b", FS.HFieldType_Binary, 8),
                                       make_field("z", FS.HFieldType_ZeroTermCharArray, 8)])]
        T = HDB.generate_cstruct(t, 1)[1]
        @test sizeof(T) == 40
        buf = UInt8[1, 0, 2, 0, 3, 0, 4, 0, reinterpret(UInt8, [1.5, 2.5])..., 1:8..., 0x41, 0x42, zeros(UInt8, 6)...]
        x = GC.@preserve buf parse_data(pointer(buf), T)
        # CBinding 生成的数组字段是 Carray（表现得像数组），Binary 是定长字节串
        @test collect(x.s) == Int16[1, 2]
        @test collect(x.us) == UInt16[3, 4]
        @test collect(x.d) == [1.5, 2.5]
        @test collect(x.b) == UInt8.(1:8)
        @test collect(x.z) == [Cchar(0x41), Cchar(0x42), zeros(Cchar, 6)...]
    end

    @testset "工具函数" begin
        @test convert_chararray_to_string(Tuple(vcat(Vector{UInt8}("hello"), zeros(UInt8, 5)))) == "hello"
        @test retcode_name(0) == "HRetCode_OK"
        @test retcode_name(-17) == "HRetCode_Continue"
        @test retcode_name(-22) == "HRetCode_Busy"
        @test startswith(retcode_name(-7), "Unknown")

        holiday_file = joinpath(mktempdir(), "holidays.txt")
        write(holiday_file, "2024-01-01,")
        dates = trade_date(holiday_file, Date(2024, 1, 1), Date(2024, 1, 10))
        @test Date(2024, 1, 1) ∉ dates
        @test length(dates) == 7
        @test next_trade_date(holiday_file, Date(2024, 1, 5)) == Date(2024, 1, 8)
        @test length(trade_date(joinpath(mktempdir(), "none.txt"), Date(2024, 1, 1), Date(2024, 1, 7))) == 5
    end

    @testset "本地库: 创建/写入/读取" begin
        mkpath(TEST_DB)
        db_id = hdb_open_db(TEST_DB)
        @test db_id != 0

        hdb_test_file_exist(db_id, TEST_FILE) == 0 && hdb_remove_file(db_id, TEST_FILE)
        @test hdb_test_file_exist(db_id, TEST_FILE) != 0

        ci_type = make_type("CodeInfo", [make_field("list_date", FS.HFieldType_Int, 4),
                                         make_field("delist_date", FS.HFieldType_Int, 4)])
        data_types = [make_type("TestData", [make_field("price", FS.HFieldType_Float, 4),
                                             make_field("volume", FS.HFieldType_Long, 8),
                                             make_field("timestamp", FS.HFieldType_Long, 8)])]

        file_id = hdb_create_file(db_id, TEST_FILE, ci_type, data_types, 64 * 1024)
        @test file_id != 0

        # 代码信息
        code_data = [Int32[20200101, 0], Int32[20200102, 0]]
        codes = [FS.HCodeInfo(symbol = car("TEST001", FS.HDB_MAX_SYMBOL_SIZE), index = 0,
                              total_items_num = 0, data = Ptr{UInt8}(pointer(code_data[1]))),
                 FS.HCodeInfo(symbol = car("TEST002", FS.HDB_MAX_SYMBOL_SIZE), index = 0,
                              total_items_num = 0, data = Ptr{UInt8}(pointer(code_data[2])))]
        GC.@preserve code_data begin
            @test hdb_write_codes(file_id, codes) == 0
        end
        @test hdb_write_codelist(file_id, "test_codelist", ["TEST001", "TEST002"]) == 0

        # 数据记录
        base_ms = Int64(datetime2unix(DateTime(2024, 1, 2, 1, 30, 0)) * 1000)
        bufs = [pack_testdata(Float32(10 + i), Int64(100 * i), Int64(i)) for i in 1:5]
        items = [FS.HDataItem(symbol = car(isodd(i) ? "TEST001" : "TEST002", FS.HDB_MAX_SYMBOL_SIZE),
                    index = 0, trading_day = 20240102, local_time = base_ms + i * 1000,
                    time_point_seq_no = 0, type_id = Int16(0), microsecond = Int16(i),
                    data = Ptr{UInt8}(pointer(bufs[i]))) for i in 1:5]
        GC.@preserve bufs begin
            @test hdb_write_items(file_id, items) == 0
        end
        @test hdb_close_file(file_id) == 0

        # 重新只读打开
        file_id, type_num, ci_type_r, dts = hdb_open_file(db_id, TEST_FILE, Int(FS.HFileAcc_ReadOnly))
        @test file_id != 0
        @test type_num == 1
        @test hdb_type_name(dts[1]) == "TestData"
        @test hdb_type_name(ci_type_r[]) == "CodeInfo"
        @test [hdb_field_name(dts[1].fields[i]) for i in 1:dts[1].field_count] == ["price", "volume", "timestamp"]

        codes_r = hdb_read_codetable(file_id, "")
        @test sort(parse_symbols(codes_r)) == ["TEST001", "TEST002"]
        @test sort(parse_symbols(hdb_read_codetable(file_id, "test_codelist"))) == ["TEST001", "TEST002"]
        @test "test_codelist" in hdb_read_all_codelists(file_id)
        ci = hdb_read_codeinfo(file_id, "TEST002")
        @test ci !== nothing && parse_symbol(ci) == "TEST002"
        @test unsafe_load(Ptr{Int32}(Ptr{UInt8}(ci.data))) == 20200102
        @test hdb_read_codeinfo(file_id, "NOPE") === nothing

        @test hdb_calc_data_items_count(file_id, "", "TestData") == 5
        @test hdb_calc_data_items_count(file_id, ["TEST001"], ["TestData"]) == 3

        task = hdb_open_read_task(file_id, "", "TestData")
        @test task != 0
        got = FS.HDataItem[]
        vals = Tuple{String,Float32,Int64,Int16}[]
        while true
            batch = hdb_read_items(task, 2)
            isempty(batch) && break
            for it in batch
                push!(got, it)
                p = Ptr{UInt8}(it.data)
                push!(vals, (parse_symbol(it), unsafe_load(Ptr{Float32}(p)), unsafe_load(Ptr{Int64}(p + 4)), it.microsecond))
            end
        end
        @test hdb_close_read_task(task) == 0
        @test length(got) == 5
        @test [v[3] for v in vals] == [100, 200, 300, 400, 500]
        @test [v[4] for v in vals] == Int16[1, 2, 3, 4, 5]
        @test all(it.type_id == 0 for it in got)
        @test all(it.trading_day == 20240102 for it in got)

        # offset < 0：每个代码每个类型最后|offset|条
        task = hdb_open_read_task(file_id, ["TEST001", "TEST002"], ["TestData"]; offset = -1)
        last_items = hdb_read_items(task, 10)
        hdb_close_read_task(task)
        @test sort(parse_symbols(last_items)) == ["TEST001", "TEST002"]

        # item_list
        task = hdb_open_read_task(file_id, "", ""; item_list = ["TEST002.TestData"])
        it2 = hdb_read_items(task, 10)
        hdb_close_read_task(task)
        @test length(it2) == 2 && all(parse_symbol(i) == "TEST002" for i in it2)

        # read_frame
        frame = hdb_read_frame(file_id, "", "TestData", ["price", "volume"])
        @test frame isa HDBFrame
        @test frame.rows_num == 5
        @test length(frame.data) == 2
        @test frame.field_types == Int32[Int(FS.HFieldType_Float), Int(FS.HFieldType_Long)]
        @test frame.data[1] == Float32[11, 12, 13, 14, 15]
        @test frame.data[2] == Int64[100, 200, 300, 400, 500]
        @test frame.trading_days == fill(Int32(20240102), 5)
        @test issorted(frame.local_times)

        @test hdb_close_file(file_id) == 0

        # 属性 / 数据类型更新（读写打开）
        file_id = hdb_open_file(db_id, TEST_FILE, Int(FS.HFileAcc_ReadWrite))[1]
        @test file_id != 0
        attr_type = make_type("Attr", [make_field("v", FS.HFieldType_Int, 4)])
        @test hdb_set_attribute(file_id, "k1", attr_type, reinterpret(UInt8, Int32[42])) == 0
        attr = hdb_get_attribute(file_id, "k1")
        @test attr !== nothing
        @test hdb_type_name(attr[1]) == "Attr"
        @test reinterpret(Int32, attr[2])[1] == 42
        @test hdb_get_attribute(file_id, "k1", 1) !== nothing  # 缓冲不足自动重试
        @test hdb_remove_attribute(file_id, "k1") == 0
        @test hdb_get_attribute(file_id, "k1") === nothing

        # update_datatypes 传入完整的数据类型数组（已有类型 + 新增类型），不能只传新增的
        new_types = vcat(data_types, [make_type("Extra", [make_field("x", FS.HFieldType_Double, 8)])])
        @test hdb_update_datatypes(file_id, new_types) == 0
        @test hdb_close_file(file_id) == 0
        _, type_num2, _, dts2 = hdb_open_file(db_id, TEST_FILE, 0, 1)  # len=1 不足时自动扩容
        @test type_num2 == 2
        @test hdb_type_name(dts2[2]) == "Extra"

        @test hdb_test_file_exist(db_id, TEST_FILE) == 0
        @test hdb_close_db(db_id) == 0
        db_id = hdb_open_db(TEST_DB)
        @test hdb_remove_file(db_id, TEST_FILE) == 0
        @test hdb_test_file_exist(db_id, TEST_FILE) != 0
        @test hdb_close_db(db_id) == 0
    end

    @testset "客户端: 连接失败处理" begin
        cid = hdb_open_client("127.0.0.1", "1", "u", "p", 1000)
        if cid == 0
            # 直接返回 0，错误码由 last_error 给出
            @test hdb_client_last_error() != 0
        else
            # 局域网环境下 hdb_open_client 可能先返回句柄，后续调用返回网络错误
            @test hdb_client_test_file_exist(cid, "x") != 0
            @test hdb_client_get_mem_files(cid) == String[]
            @test hdb_close_client(cid) == 0
        end
    end
end
