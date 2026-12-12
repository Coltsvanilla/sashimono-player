/* ffconst.goose を作る道具。FFmpeg と libass の「構造体の中の位置」と「定数」を、ヘッダーから書き出す。
 * Goose は C の構造体の中を直接読めないので、位置(offsetof)を定数にして、メモリを読み書きして使う。
 *   gcc tools/gen-ffconst.c -o gen-ffconst && ./gen-ffconst > ffconst.goose
 * FFmpeg を入れ替えたら、これを作り直す(ffconst.goose の先頭の版の番号を、起動のときに確かめる)。
 */
#include <stddef.h>
#include <stdio.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/samplefmt.h>
#include <libavutil/pixfmt.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>
#include <ass/ass.h>

#define OFF(name, type, field) printf("let %s: u64 = %zu;\n", name, offsetof(type, field))
#define SZ(name, type) printf("let %s: u64 = %zu;\n", name, sizeof(type))
#define C(name, val) printf("let %s = %lld;\n", name, (long long)(val))

int main(void) {
    printf("// 作ったもの: tools/gen-ffconst.c(FFmpeg と libass のヘッダーから)。手で直さない\n");
    C("FF_AVUTIL_MAJOR", LIBAVUTIL_VERSION_MAJOR);
    C("FF_AVCODEC_MAJOR", LIBAVCODEC_VERSION_MAJOR);
    C("FF_AVFORMAT_MAJOR", LIBAVFORMAT_VERSION_MAJOR);
    C("FF_SWSCALE_MAJOR", LIBSWSCALE_VERSION_MAJOR);
    C("FF_SWRESAMPLE_MAJOR", LIBSWRESAMPLE_VERSION_MAJOR);
    C("LIBASS_VERSION_CODE", LIBASS_VERSION);

    OFF("O_FMT_NB_STREAMS", AVFormatContext, nb_streams);
    OFF("O_FMT_STREAMS", AVFormatContext, streams);
    OFF("O_FMT_START_TIME", AVFormatContext, start_time);
    OFF("O_FMT_DURATION", AVFormatContext, duration);
    OFF("O_FMT_METADATA", AVFormatContext, metadata);

    OFF("O_ST_CODECPAR", AVStream, codecpar);
    OFF("O_ST_TIME_BASE", AVStream, time_base);
    OFF("O_ST_METADATA", AVStream, metadata);
    OFF("O_ST_DISPOSITION", AVStream, disposition);
    OFF("O_ST_DISCARD", AVStream, discard);
    OFF("O_ST_ATTACHED_PIC", AVStream, attached_pic);

    OFF("O_CP_CODEC_TYPE", AVCodecParameters, codec_type);
    OFF("O_CP_CODEC_ID", AVCodecParameters, codec_id);
    OFF("O_CP_EXTRADATA", AVCodecParameters, extradata);
    OFF("O_CP_EXTRADATA_SIZE", AVCodecParameters, extradata_size);

    OFF("O_CTX_WIDTH", AVCodecContext, width);
    OFF("O_CTX_HEIGHT", AVCodecContext, height);
    OFF("O_CTX_SUB_HEADER", AVCodecContext, subtitle_header);
    OFF("O_CTX_SUB_HEADER_SIZE", AVCodecContext, subtitle_header_size);
    OFF("O_CTX_PKT_TIMEBASE", AVCodecContext, pkt_timebase);
    OFF("O_CTX_THREAD_COUNT", AVCodecContext, thread_count);

    OFF("O_FR_DATA", AVFrame, data);
    OFF("O_FR_LINESIZE", AVFrame, linesize);
    OFF("O_FR_EXT_DATA", AVFrame, extended_data);
    OFF("O_FR_WIDTH", AVFrame, width);
    OFF("O_FR_HEIGHT", AVFrame, height);
    OFF("O_FR_NB_SAMPLES", AVFrame, nb_samples);
    OFF("O_FR_FORMAT", AVFrame, format);
    OFF("O_FR_PTS", AVFrame, pts);
    OFF("O_FR_BEST_EFFORT", AVFrame, best_effort_timestamp);
    OFF("O_FR_SAMPLE_RATE", AVFrame, sample_rate);
    OFF("O_FR_CH_LAYOUT", AVFrame, ch_layout);
    OFF("O_FR_COLORSPACE", AVFrame, colorspace);
    OFF("O_FR_COLOR_RANGE", AVFrame, color_range);

    OFF("O_PK_PTS", AVPacket, pts);
    OFF("O_PK_DURATION", AVPacket, duration);
    OFF("O_PK_DATA", AVPacket, data);
    OFF("O_PK_SIZE", AVPacket, size);
    OFF("O_PK_STREAM_INDEX", AVPacket, stream_index);

    SZ("SZ_AVSUBTITLE", AVSubtitle);
    OFF("O_SUB_END_DISPLAY", AVSubtitle, end_display_time);
    OFF("O_SUB_NUM_RECTS", AVSubtitle, num_rects);
    OFF("O_SUB_RECTS", AVSubtitle, rects);
    OFF("O_SR_TYPE", AVSubtitleRect, type);
    OFF("O_SR_ASS", AVSubtitleRect, ass);

    SZ("SZ_AVCHANNELLAYOUT", AVChannelLayout);
    OFF("O_CHL_ORDER", AVChannelLayout, order);
    OFF("O_CHL_NB_CHANNELS", AVChannelLayout, nb_channels);

    OFF("O_DE_VALUE", AVDictionaryEntry, value);
    OFF("O_CD_PROPS", AVCodecDescriptor, props);

    OFF("O_ASSI_W", ASS_Image, w);
    OFF("O_ASSI_H", ASS_Image, h);
    OFF("O_ASSI_STRIDE", ASS_Image, stride);
    OFF("O_ASSI_BITMAP", ASS_Image, bitmap);
    OFF("O_ASSI_COLOR", ASS_Image, color);
    OFF("O_ASSI_DST_X", ASS_Image, dst_x);
    OFF("O_ASSI_DST_Y", ASS_Image, dst_y);
    OFF("O_ASSI_NEXT", ASS_Image, next);

    C("AV_NOPTS", AV_NOPTS_VALUE);
    C("AV_TIME_BASE_I", AV_TIME_BASE);
    C("AVMEDIA_VIDEO", AVMEDIA_TYPE_VIDEO);
    C("AVMEDIA_AUDIO", AVMEDIA_TYPE_AUDIO);
    C("AVMEDIA_SUBTITLE", AVMEDIA_TYPE_SUBTITLE);
    C("AVMEDIA_ATTACHMENT", AVMEDIA_TYPE_ATTACHMENT);
    C("AV_DISP_ATTACHED_PIC", AV_DISPOSITION_ATTACHED_PIC);
    C("AVDISCARD_NONE_I", AVDISCARD_DEFAULT);
    C("AVDISCARD_ALL_I", AVDISCARD_ALL);
    C("AV_PROP_TEXT_SUB", AV_CODEC_PROP_TEXT_SUB);
    C("SUBTITLE_ASS_I", SUBTITLE_ASS);
    C("AV_PIX_FMT_RGBA_I", AV_PIX_FMT_RGBA);
    C("AV_SAMPLE_FMT_FLT_I", AV_SAMPLE_FMT_FLT);
    C("AV_CH_ORDER_UNSPEC", AV_CHANNEL_ORDER_UNSPEC);
    C("SWS_BILINEAR_I", SWS_BILINEAR);
    C("SWS_CS_ITU709_I", SWS_CS_ITU709);
    C("SWS_CS_ITU601_I", SWS_CS_ITU601);
    C("SWS_CS_BT2020_I", SWS_CS_BT2020);
    C("SWS_CS_DEFAULT_I", SWS_CS_DEFAULT);
    C("AVCOL_SPC_BT709_I", AVCOL_SPC_BT709);
    C("AVCOL_SPC_BT470BG_I", AVCOL_SPC_BT470BG);
    C("AVCOL_SPC_SMPTE170M_I", AVCOL_SPC_SMPTE170M);
    C("AVCOL_SPC_BT2020_NCL_I", AVCOL_SPC_BT2020_NCL);
    C("AVCOL_SPC_BT2020_CL_I", AVCOL_SPC_BT2020_CL);
    C("AVCOL_RANGE_JPEG_I", AVCOL_RANGE_JPEG);
    C("AVSEEK_BACKWARD", AVSEEK_FLAG_BACKWARD);
    C("AVERROR_EAGAIN", AVERROR(EAGAIN));
    C("AVERROR_EOF_I", AVERROR_EOF);
    C("ASS_FONTPROVIDER_AUTODETECT_I", ASS_FONTPROVIDER_AUTODETECT);
    return 0;
}
