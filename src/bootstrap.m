#include <stdio.h>
int bootDAC(const char *path);
int main(int argc,const char **argv) {
    if (argc!=2) { fputs("Usage: bootstrap path/to/KORGUA\n",stderr); return 2; }
    return bootDAC(argv[1]);
}
