using ChunkCodecCore: try_encode!, try_decode!, try_find_decoded_size, can_concatenate, encode, decode, is_size, DecodedSizeError, MaybeSize
using ChunkCodecLibLz4
using ChunkCodecTests: test_codec
using Test: @testset, @test_throws, @test

@testset "default" begin
    test_codec(LZ4ASDFCodec(), LZ4ASDFEncodeOptions(), LZ4ASDFDecodeOptions(); trials=1000)
end
@testset "compressionLevel options" begin
    # Compression level is clamped
    for compressionLevel in [typemin(Int128); -30:13; typemax(Int128)]
        test_codec(
            LZ4ASDFCodec(),
            LZ4ASDFEncodeOptions(; compressionLevel),
            LZ4ASDFDecodeOptions();
            trials=3,
        )
    end
end
@testset "blockSize options" begin
    # out of range options
    for blockSize in Any[0, -1, typemin(Int32), ChunkCodecLibLz4.LZ4_MAX_INPUT_SIZE+1, Int64(2)^32]
        @test_throws ArgumentError LZ4ASDFEncodeOptions(;blockSize)
    end
    for blockSize in [1:6; 2^10; 2^20; 2^22; 2^30; ChunkCodecLibLz4.LZ4_MAX_INPUT_SIZE;]
        test_codec(
            LZ4ASDFCodec(),
            LZ4ASDFEncodeOptions(; blockSize),
            LZ4ASDFDecodeOptions();
            trials=10,
        )
    end
end
@testset "concatenation and truncation" begin
    for blockSize in (1,2,5,999,1000,1001,10000)
        e = LZ4ASDFEncodeOptions(;blockSize)
        d = LZ4ASDFDecodeOptions()
        u = rand(UInt8, 1000)
        c = encode(e, u)
        @test decode(d, c) == u
        @test can_concatenate(d)
        @test decode(d, [c; c;]) == [u; u;]
        # find the block boundaries
        boundaries = Int[0]
        while boundaries[end] < length(c)
            n = Int(ntoh(reinterpret(UInt32, c[boundaries[end]+1:boundaries[end]+4])[1]))
            push!(boundaries, boundaries[end] + 4 + n)
        end
        @test boundaries[end] == length(c)
        @test length(boundaries) == cld(1000, blockSize) + 1
        # a prefix that ends at a block boundary is a valid stream
        for (k, b) in enumerate(boundaries)
            @test decode(d, c[1:b]) == u[1:min((k-1)*blockSize, end)]
        end
        for i in 0:length(c)-1
            i ∈ boundaries && continue
            @test_throws LZ4DecodingError decode(d, c[1:i])
        end
        @test_throws LZ4DecodingError decode(d, [c; 0x00;])
    end
end
@testset "decoding errors" begin
    d = LZ4ASDFDecodeOptions()
    @test try_find_decoded_size(d, UInt8[]) == 0
    @test decode(d, UInt8[]) == UInt8[]
    # incomplete block size
    for n in 1:3
        @test_throws LZ4DecodingError("unexpected end of input") decode(d, zeros(UInt8, n))
    end
    # block size larger than the remaining input
    @test_throws LZ4DecodingError("unexpected end of input") decode(d, [
        reinterpret(UInt8, [hton(UInt32(5))]);
        [0x01, 0x00, 0x00, 0x00];
    ])
    # block size is unsigned
    @test_throws LZ4DecodingError("unexpected end of input") decode(d, [
        reinterpret(UInt8, [hton(typemax(UInt32))]);
        [0x01, 0x00, 0x00, 0x00, 0x00];
    ])
    # block too small to hold the decoded size
    @test_throws LZ4DecodingError("unexpected end of input") decode(d, reinterpret(UInt8, [hton(UInt32(0))]))
    @test_throws LZ4DecodingError("unexpected end of input") decode(d, [
        reinterpret(UInt8, [hton(UInt32(3))]);
        [0x01, 0x00, 0x00];
    ])
    # invalid blocks, see numcodecs.jl
    @test_throws LZ4DecodingError("decoded size is negative") decode(d, [
        reinterpret(UInt8, [hton(UInt32(5))]);
        [0xFF, 0xFF, 0xFF, 0xFF, 0x00];
    ])
    @test_throws LZ4DecodingError("saved decoded size is not correct") decode(d, [
        reinterpret(UInt8, [hton(UInt32(5))]);
        [0x01, 0x00, 0x00, 0x00, 0x00];
    ])
    @test_throws LZ4DecodingError("src is malformed") decode(d, [
        reinterpret(UInt8, [hton(UInt32(7))]);
        [0x02, 0x00, 0x00, 0x00, 0x30, 0x12, 0x34];
    ])
    # valid blocks
    c = [
        reinterpret(UInt8, [hton(UInt32(6))]);
        [0x01, 0x00, 0x00, 0x00, 0x10, 0xaa];
        reinterpret(UInt8, [hton(UInt32(7))]);
        [0x02, 0x00, 0x00, 0x00, 0x20, 0x12, 0x34];
    ]
    @test try_find_decoded_size(d, c) == 3
    @test decode(d, c) == [0xaa, 0x12, 0x34]
    @test_throws DecodedSizeError(2, MaybeSize(-3)) decode(d, c; max_size=Int64(2))
    # errors in later blocks are found before decoding starts
    @test_throws LZ4DecodingError("unexpected end of input") try_find_decoded_size(d, [c; 0x00;])
    @test_throws LZ4DecodingError("unexpected end of input") try_decode!(d, zeros(UInt8, 3), [c; 0x00;])
end
@testset "encoding without enough space" begin
    e = LZ4ASDFEncodeOptions(; blockSize=32)
    d = LZ4ASDFDecodeOptions()
    u = rand(UInt8, 1024)
    c = encode(e, u)
    @test decode(d, c) == u
    buffer = zeros(UInt8, length(c))
    @test Int64(try_encode!(e, buffer, u)) == length(c)
    @test buffer == c
    for i in 1:length(c)
        @test !is_size(try_encode!(e, c[1:i-1], u))
    end
    # zero length
    @test try_encode!(e, UInt8[], UInt8[]) === MaybeSize(0)
    @test encode(e, UInt8[]) == UInt8[]
    # one length, 4 + 4 bytes of headers and a 2 byte lz4 block
    u = UInt8[0x00]
    c = zeros(UInt8, 10)
    @test Int64(try_encode!(e, c, u)) == length(c)
    @test decode(d, c) == u
    for i in 1:length(c)
        @test !is_size(try_encode!(e, c[1:i-1], u))
    end
end
@testset "python asdf reference" begin
    # Generated with asdf 5.3.1 and python-lz4 4.4.5 using
    # from asdf._compression import Lz4Compressor
    # b"".join(Lz4Compressor().compress(memoryview(data), compression_block_size=8))
    e = LZ4ASDFEncodeOptions(; blockSize=8)
    d = LZ4ASDFDecodeOptions()
    # data = numpy.arange(6, dtype="<i4")
    data = collect(reinterpret(UInt8, htol.(Int32.(0:5))))
    c = UInt8[
        0x00, 0x00, 0x00, 0x0d, 0x08, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x0d, 0x08, 0x00, 0x00, 0x00, 0x80, 0x02, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x0d, 0x08, 0x00, 0x00, 0x00, 0x80, 0x04, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00,
    ]
    @test try_find_decoded_size(d, c) == 24
    @test decode(d, c) == data
    @test encode(e, data) == c
    # data = numpy.zeros(40, dtype=numpy.uint8), default compression_block_size
    c = UInt8[0x00, 0x00, 0x00, 0x0f, 0x28, 0x00, 0x00, 0x00, 0x1f, 0x00, 0x01, 0x00, 0x0f, 0x50, 0x00, 0x00, 0x00, 0x00, 0x00]
    @test decode(d, c) == zeros(UInt8, 40)
end
