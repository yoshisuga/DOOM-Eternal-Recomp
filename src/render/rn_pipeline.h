// Shaders, pipelines and draws on Metal (rn_shader.m, rn_pipeline.m, rn_draw.m).
#pragma once
#include "rn.h"

// a shader object (141c12a20): the stage's SPIR-V (the build-time input of tools/shaders.py) and its hash, which
// names its Metal function s_<hash> in doom.metallib
typedef struct RnShader {
    uint64_t hash;          // FNV-1a 64 of the SPIR-V
    uint32_t *spirv;        // NULL: not kept (rn_shader_create)
    uint32_t words;
    char name[96];          // the program's name (the engine's, for logs)
} RnShader;

// the manifest's view of one shader: which buffer indices its argument buffers and push constants take, and where
// each (set, binding) sits in its argument buffers
enum { RN_VERT, RN_FRAG, RN_COMP, RN_STAGES };
#define RN_SETS 8
typedef struct RnField { uint8_t set; uint8_t kind; uint16_t binding; uint32_t offset, count; } RnField;
typedef struct RnShaderInfo {
    uint64_t hash;
    int stage;
    int push_index;                 // -1: none
    int set_index[RN_SETS];         // buffer index of the set's argument buffer, -1: unused
    uint32_t set_size[RN_SETS];
    uint8_t set_gaps[RN_SETS];
    uint64_t set_sig[RN_SETS];      // rn_draw.m: the set's field layout hash (0: not computed yet)      // rn_draw.m: 0 not checked yet, 1 the fields fill the set, 2 some bytes no field covers
    RnField *field; uint32_t nfield;
    uint32_t wg[3];
    int rt_index;                   // a ray tracing module: its index in rt.metal's RtSets + 1 (0: not one)
} RnShaderInfo;
int rn_rt_modules(void);            // how many ray tracing modules the library has
void *rn_library_function(const char *name);   // retained id<MTLFunction>, NULL if absent
RnShaderInfo *rn_shader_info(uint64_t hash);
void *rn_shader_function(uint64_t hash);   // retained id<MTLFunction>

// vertex buffer binding b -> Metal buffer index (from the top, clear of argument buffers and push constants)
#define RN_VB_INDEX(b) (30 - (b))

// a render pass cache entry: the target formats pipelines are built for
typedef struct RnPassInfo { uint32_t ncolor; uint32_t color[8]; uint32_t depth; } RnPassInfo;

typedef struct RnPipeline {
    void *mtl;                      // id<MTLRenderPipelineState>
    void *dss;                      // id<MTLDepthStencilState>
    RnShaderInfo *stage[RN_STAGES];
    bool compute;                   // mtl: id<MTLComputePipelineState>
    int prim;                       // MTLPrimitiveType
    int cull; bool ccw, depth_bias, clip, fill_lines, blend_const;
    float blend[4];                 // VkPipelineColorBlendStateCreateInfo.blendConstants (CONSTANT_* factors)
    char name[96];
    // stencil test on: the engine sets the compare and write masks per draw (dynamic state, ctx+0x1b8 bits 28..35),
    // so there is one depth-stencil state per mask value, made on first use (rn_pipeline_dss)
    void *dsd;                      // MTLDepthStencilDescriptor (retained)
    void *_Atomic *dss_mask;        // [256] id<MTLDepthStencilState>
} RnPipeline;
void *rn_pipeline_dss(RnPipeline *p, uint32_t mask);   // id<MTLDepthStencilState> for this stencil mask
