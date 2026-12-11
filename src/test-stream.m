#include "playback.h"
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
typedef struct {unsigned frames,limit; int started;} Test;
static void silence(void *p,float *buf,unsigned frames) {
    memset(buf,0,frames*2*sizeof(float));
    ((Test *)p)->frames+=frames;
}
static int running(void *p) { Test *t=p; return t->frames<t->limit; }
static void started(void *p,int success) { ((Test *)p)->started=success; }
int main(int argc,char **argv) {
    if (argc!=3 && argc!=4) return 2;
    unsigned rate=(unsigned)strtoul(argv[2],NULL,10);
    unsigned seconds=argc==4 ? (unsigned)strtoul(argv[3],NULL,10) : 1;
    if (!seconds || seconds>600 || rate>192000) return 2;
    Test t={.limit=rate*seconds};
    int err=playDAC(argv[1],rate,silence,running,started,&t);
    printf("rate=%u frames=%u started=%d result=%d\n",rate,t.frames,t.started,err);
    return err;
}
