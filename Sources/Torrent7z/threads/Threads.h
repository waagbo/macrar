// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// What LzFindMt.c needs from 7-Zip's Threads.h, which only has a Windows version in 4.65. The functions are
// static because the 7-Zip in ../SevenZip has the same names.
#ifndef MACRAR_THREADS_H
#define MACRAR_THREADS_H

#include <pthread.h>
#include <pthread/qos.h>
#include <stdbool.h>
#include <stdlib.h>
#include "../lzma465/Types.h"

typedef struct { pthread_t thread; bool exists; } CThread;
#define Thread_Construct(p) ((p)->exists = false)
#define Thread_WasCreated(p) ((p)->exists)

// A count that threads wait for. An event is one that never goes above 1.
typedef struct { pthread_mutex_t lock; pthread_cond_t changed; UInt32 count, most; bool exists; } CSemaphore;
#define Semaphore_Construct(p) ((p)->exists = false)

typedef CSemaphore CAutoResetEvent;
#define Event_Construct(p) Semaphore_Construct(p)
#define AutoResetEvent_CreateNotSignaled(p) Semaphore_Create(p, 0, 1)
#define Event_Set(p) Semaphore_Release1(p)
#define Event_Wait(p) Semaphore_Wait(p)
#define Event_Close(p) Semaphore_Close(p)

typedef pthread_mutex_t CCriticalSection;
#define CriticalSection_Delete(p) pthread_mutex_destroy(p)
#define CriticalSection_Enter(p) pthread_mutex_lock(p)
#define CriticalSection_Leave(p) pthread_mutex_unlock(p)

typedef struct { unsigned (*start)(void *); void *parameter; } Work;

static void *Thread_Run(void *argument)
{
    Work work = *(Work *)argument;
    free(argument);
    work.start(work.parameter);
    return NULL;
}

static WRes Thread_Create(CThread *p, unsigned (*start)(void *), void *parameter)
{
    Work *work = malloc(sizeof(Work));
    if (!work) return 1;
    *work = (Work){ start, parameter };
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    // As important as the thread that waits for it.
    pthread_attr_set_qos_class_np(&attributes, qos_class_self(), 0);
    int error = pthread_create(&p->thread, &attributes, Thread_Run, work);
    pthread_attr_destroy(&attributes);
    if (error) free(work);
    p->exists = !error;
    return error;
}

static WRes Thread_Wait(CThread *p) { return p->exists ? pthread_join(p->thread, NULL) : 1; }
static WRes Thread_Close(CThread *p) { p->exists = false; return 0; }

static WRes Semaphore_Create(CSemaphore *p, UInt32 count, UInt32 most)
{
    int error = pthread_mutex_init(&p->lock, NULL);
    if (error) return error;
    if ((error = pthread_cond_init(&p->changed, NULL))) { pthread_mutex_destroy(&p->lock); return error; }
    p->count = count;
    p->most = most;
    p->exists = true;
    return 0;
}

static WRes Semaphore_Release1(CSemaphore *p)
{
    pthread_mutex_lock(&p->lock);
    if (p->count < p->most) p->count++;
    pthread_cond_signal(&p->changed);
    pthread_mutex_unlock(&p->lock);
    return 0;
}

static WRes Semaphore_Wait(CSemaphore *p)
{
    pthread_mutex_lock(&p->lock);
    while (p->count == 0) pthread_cond_wait(&p->changed, &p->lock);
    p->count--;
    pthread_mutex_unlock(&p->lock);
    return 0;
}

static WRes Semaphore_Close(CSemaphore *p)
{
    if (!p->exists) return 0;
    p->exists = false;
    pthread_cond_destroy(&p->changed);
    return pthread_mutex_destroy(&p->lock);
}

static WRes Event_Reset(CAutoResetEvent *p)
{
    pthread_mutex_lock(&p->lock);
    p->count = 0;
    pthread_mutex_unlock(&p->lock);
    return 0;
}

static WRes CriticalSection_Init(CCriticalSection *p)
{
    pthread_mutexattr_t attributes;
    pthread_mutexattr_init(&attributes);
    pthread_mutexattr_settype(&attributes, PTHREAD_MUTEX_RECURSIVE); // as on Windows
    int error = pthread_mutex_init(p, &attributes);
    pthread_mutexattr_destroy(&attributes);
    return error;
}

#endif
