extern void LiquidGlassDylibInit(void);

__attribute__((constructor))
static void dylib_entry(void) {
    LiquidGlassDylibInit();
}
